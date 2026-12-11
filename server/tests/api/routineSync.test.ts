import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { findOrCreateAccountForIdentity } from "../../src/api/db/accounts";
import { createSession } from "../../src/api/db/sessions";
import { hardDeleteUser, requestAccountDeletion } from "../../src/api/db/accountDeletion";
import { handlePullRoutines, makeUploadRoutinesHandler } from "../../src/api/routes/syncRoutines";
import { handlePullWorkouts, makeUploadWorkoutsHandler } from "../../src/api/routes/syncWorkouts";
import { requireSession } from "../../src/api/middleware/requireSession";
import type { AuthedEnv } from "../../src/api/types";
import { createTestDatabase } from "./support/sqliteD1";

const NOW = 1_800_000_100;

type Routine = Record<string, unknown> & { id: string; changeSeq: number; deleted: boolean; steps: Step[] | null };
type Step = Record<string, unknown> & { id: string; order: number };
type UploadBody = {
	changeSeq: number;
	routineSyncVersion?: number;
	revisionVersion?: number;
	accepted: { id: string; changeSeq: number }[];
	conflicts: { id: string; server: Routine | null }[];
	error?: { code: string };
};

async function setup() {
	const db = await createTestDatabase();
	const app = new Hono<AuthedEnv>();
	app.post("/v1/sync/routines", requireSession({ now: () => NOW }), makeUploadRoutinesHandler({ now: () => NOW }));
	app.get("/v1/sync/routines", requireSession({ now: () => NOW }), handlePullRoutines);
	app.post("/v1/sync/workouts", requireSession({ now: () => NOW }), makeUploadWorkoutsHandler({ now: () => NOW }));
	app.get("/v1/sync/workouts", requireSession({ now: () => NOW }), handlePullWorkouts);
	const env = { DB: db } as unknown as AuthedEnv["Bindings"];
	const signIn = async (sub: string) => {
		const account = await findOrCreateAccountForIdentity(db, { provider: "apple", subject: sub }, NOW);
		return (await createSession(db, account.user.id, { now: NOW })).token;
	};
	const token = await signIn("apple-routines");
	const upload = async (routines: unknown[], as = token) => {
		const response = await app.request(
			"/v1/sync/routines",
			{ method: "POST", headers: { authorization: `Bearer ${as}`, "content-type": "application/json" }, body: JSON.stringify({ routines }) },
			env,
		);
		return { status: response.status, body: (await response.json()) as UploadBody };
	};
	const pull = async (since = 0, as = token) => {
		const response = await app.request(`/v1/sync/routines?since=${since}`, { headers: { authorization: `Bearer ${as}` } }, env);
		return (await response.json()) as { changeSeq: number; hasMore: boolean; routineSyncVersion?: number; routines: Routine[] };
	};
	const uploadWorkouts = async (body: unknown) =>
		(
			await app.request(
				"/v1/sync/workouts",
				{ method: "POST", headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, body: JSON.stringify(body) },
				env,
			)
		).status;
	const pullWorkouts = async () =>
		(await (await app.request("/v1/sync/workouts?since=0", { headers: { authorization: `Bearer ${token}` } }, env)).json()) as {
			stepResults: Record<string, unknown>[];
		};
	return { db, token, signIn, upload, pull, uploadWorkouts, pullWorkouts };
}

const R = "00000000-0000-4000-8000-00000000r001".replace("r", "a");
const G = "00000000-0000-4000-8000-0000000000g1".replace("g", "b");
const step = (id: string, order: number, extra: Record<string, unknown> = {}) => ({
	id, order, title: `種目${order}`, sets: 3, repsTarget: 8, restSeconds: 90, note: "", isWarmup: false,
	exerciseId: null, supersetGroupId: null, updatedAt: null, ...extra,
});
const routine = (id: string, base: number | null, extra: Record<string, unknown> = {}) => ({
	id, baseChangeSeq: base, name: "胸の日", origin: "userSaved", isPinned: false, createdAt: 1_700_000_000,
	updatedAt: 1_700_000_500, steps: [step("s1", 0), step("s2", 1)], ...extra,
});

describe("routine sync", () => {
	it("round-trips a routine with every step field, superset and order", async () => {
		const { upload, pull } = await setup();
		const steps = [
			step("s1", 0, { isWarmup: true, note: "軽く", restSeconds: 30, updatedAt: 1_700_000_400 }),
			step("s2", 1, { exerciseId: "bench_press", supersetGroupId: G, sets: 4, repsTarget: 6 }),
			step("s3", 2, { exerciseId: "row", supersetGroupId: G }),
		];
		const res = await upload([routine(R, null, { steps, isPinned: true, origin: "freeWorkout" })]);
		expect(res.status).toBe(200);
		expect(res.body.routineSyncVersion).toBe(1);
		expect(res.body.revisionVersion).toBe(1);
		expect(res.body.accepted).toEqual([{ id: R, changeSeq: res.body.changeSeq }]);
		const page = await pull();
		expect(page.routineSyncVersion).toBe(1);
		expect(page.routines).toHaveLength(1);
		const got = page.routines[0]!;
		expect(got).toMatchObject({ id: R, deleted: false, name: "胸の日", origin: "freeWorkout", isPinned: true,
			createdAt: 1_700_000_000, updatedAt: 1_700_000_500, changeSeq: res.body.changeSeq });
		expect(got.steps).toEqual(steps);
	});

	it("requires baseChangeSeq on every record", async () => {
		const { upload, pull } = await setup();
		const { baseChangeSeq: _, ...unconditional } = routine(R, null);
		const res = await upload([unconditional]);
		expect(res.status).toBe(400);
		expect((await pull()).routines).toHaveLength(0);
	});

	it("writes on the stored revision, reports a stale one as a conflict with the stored routine", async () => {
		const { upload, pull } = await setup();
		const first = await upload([routine(R, null)]);
		const v1 = first.body.changeSeq;
		const reordered = [step("s2", 0), step("s1", 1)];
		const second = await upload([routine(R, v1, { steps: reordered, name: "並べ替え" })]);
		expect(second.body.accepted).toEqual([{ id: R, changeSeq: second.body.changeSeq }]);
		// Another device still on v1.
		const stale = await upload([routine(R, v1, { name: "古い編集" })]);
		expect(stale.status).toBe(200);
		expect(stale.body.accepted).toEqual([]);
		expect(stale.body.conflicts[0]?.server).toMatchObject({ name: "並べ替え", changeSeq: second.body.changeSeq });
		expect(stale.body.conflicts[0]?.server?.steps?.map((s) => s.id)).toEqual(["s2", "s1"]);
		expect((await pull()).routines[0]).toMatchObject({ name: "並べ替え" });
	});

	it("never overwrites an existing routine with a null base, and a lost-response retry is accepted without a write", async () => {
		const { upload } = await setup();
		const first = await upload([routine(R, null)]);
		const retry = await upload([routine(R, null)]);
		expect(retry.body.accepted).toEqual([{ id: R, changeSeq: first.body.changeSeq }]);
		expect(retry.body.changeSeq).toBe(first.body.changeSeq);
		const other = await upload([routine(R, null, { name: "別端末で新規" })]);
		expect(other.body.conflicts.map((c) => c.id)).toEqual([R]);
	});

	it("a delete is a tombstone every device pulls, and it is never revived", async () => {
		const { upload, pull } = await setup();
		const first = await upload([routine(R, null)]);
		const del = await upload([{ id: R, baseChangeSeq: first.body.changeSeq, deleted: true }]);
		expect(del.body.accepted).toHaveLength(1);
		const page = await pull(first.body.changeSeq);
		expect(page.routines).toEqual([expect.objectContaining({ id: R, deleted: true, name: null, steps: null })]);
		const revive = await upload([routine(R, del.body.changeSeq)]);
		expect(revive.status).toBe(200);
		expect(revive.body.conflicts[0]?.server).toMatchObject({ deleted: true });
	});

	it("deleting a routine leaves the workout history that used it untouched", async () => {
		const { upload, uploadWorkouts, pullWorkouts } = await setup();
		const first = await upload([routine(R, null)]);
		expect(
			await uploadWorkouts({
				sessions: [{ id: "w1", startedAt: NOW - 3600, endedAt: NOW, status: "completed", routineId: R, baseChangeSeq: null }],
				stepResults: [{ id: "x1", sessionId: "w1", exerciseName: "種目0", orderIndex: 0, reps: 8, weightKg: 60,
					stepId: "s1", setIndex: 0, done: true, baseChangeSeq: null }],
			}),
		).toBe(200);
		await upload([{ id: R, baseChangeSeq: first.body.changeSeq, deleted: true }]);
		const history = await pullWorkouts();
		expect(history.stepResults).toEqual([expect.objectContaining({ id: "x1", stepId: "s1", exerciseName: "種目0", deleted: false })]);
	});

	it("keeps accounts apart: the same routine id is a different record per user", async () => {
		const { upload, pull, signIn } = await setup();
		await upload([routine(R, null)]);
		const other = await signIn("apple-other");
		expect((await pull(0, other)).routines).toEqual([]);
		const theirs = await upload([routine(R, null, { name: "別アカウント" })], other);
		expect(theirs.body.accepted).toHaveLength(1);
		expect((await pull()).routines[0]).toMatchObject({ name: "胸の日" });
	});

	it("refuses one step id in two routines of one upload, and malformed steps", async () => {
		const { upload } = await setup();
		const twice = await upload([routine(R, null), routine("r2", null)]);
		expect(twice.status).toBe(400);
		const bad = await upload([routine(R, null, { steps: [step("s1", 0, { sets: 0 })] })]);
		expect(bad.status).toBe(400);
		const extra = await upload([routine(R, null, { steps: [{ ...step("s1", 0), unknown: 1 }] })]);
		expect(extra.status).toBe(400);
	});

	it("pages by sequence and the cursor never skips a routine", async () => {
		const { upload, pull } = await setup();
		const seqs: number[] = [];
		for (let i = 0; i < 3; i++) {
			const res = await upload([routine(`r${i}`, null, { steps: [step(`s${i}`, 0)] })]);
			seqs.push(res.body.changeSeq);
		}
		const all = await pull(0);
		expect(all.routines.map((r) => r.id)).toEqual(["r0", "r1", "r2"]);
		expect(all.hasMore).toBe(false);
		const after = await pull(seqs[0]);
		expect(after.routines.map((r) => r.id)).toEqual(["r1", "r2"]);
		expect(after.changeSeq).toBe(seqs[2]);
	});

	it("counts routines against the account's quota", async () => {
		const { upload, db } = await setup();
		await upload([routine(R, null), routine("r2", null, { steps: [step("t1", 0)] })]);
		const row = await db.prepare(`SELECT routine_count FROM user_storage_usage`).first<{ routine_count: number }>();
		expect(row?.routine_count).toBe(2);
	});
	it("a deleting account can no longer write routines, and hard deletion removes them", async () => {
		const { upload, db, signIn } = await setup();
		const other = await signIn("apple-keep");
		await upload([routine(R, null)]);
		await upload([routine(R, null)], other);
		const ids = await db.prepare(`SELECT DISTINCT user_id FROM routines ORDER BY rowid`).all<{ user_id: string }>();
		const victim = ids.results[0]!.user_id;
		await requestAccountDeletion(db, victim, NOW);
		const late = await upload([routine("r9", null, { steps: [step("z1", 0)] })]);
		expect(late.status).toBe(401);
		await hardDeleteUser(db, victim);
		const left = await db.prepare(`SELECT user_id FROM routines`).all<{ user_id: string }>();
		expect(left.results.map((r) => r.user_id)).not.toContain(victim);
		expect(left.results).toHaveLength(1);
	});
});
