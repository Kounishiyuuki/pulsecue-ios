import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { findOrCreateAccountForIdentity } from "../../src/api/db/accounts";
import { createSession } from "../../src/api/db/sessions";
import { currentChangeSeq, uploadWorkoutData } from "../../src/api/db/workoutSync";
import { requireSession } from "../../src/api/middleware/requireSession";
import { handlePullWorkouts, makeUploadWorkoutsHandler } from "../../src/api/routes/syncWorkouts";
import type { AuthedEnv, SqlDatabase, SqlStatement } from "../../src/api/types";
import { type TestDatabase, createTestDatabase } from "./support/sqliteD1";

// Conditional writes (REVISION_VERSION 1): a record sent with baseChangeSeq is
// written only when the server still holds that revision.

const NOW = 1_800_000_100;

type Body = {
	changeSeq: number;
	revisionVersion?: number;
	setMetadataVersion?: number;
	revisionRequired?: boolean;
	error?: { code: string };
	accepted: { sessions: { id: string; changeSeq: number }[]; stepResults: { id: string; changeSeq: number }[] };
	conflicts: {
		sessions: { id: string; server: Record<string, unknown> | null }[];
		stepResults: { id: string; server: Record<string, unknown> | null }[];
	};
};

async function setup(subject = "apple-sub-rev", extraEnv: Record<string, string> = {}) {
	const db = await createTestDatabase();
	const app = new Hono<AuthedEnv>();
	app.post("/v1/sync/workouts", requireSession({ now: () => NOW }), makeUploadWorkoutsHandler({ now: () => NOW }));
	app.get("/v1/sync/workouts", requireSession({ now: () => NOW }), handlePullWorkouts);
	const env = { DB: db, ...extraEnv } as unknown as AuthedEnv["Bindings"];
	const signIn = async (sub: string) => {
		const account = await findOrCreateAccountForIdentity(db, { provider: "apple", subject: sub }, NOW);
		const issued = await createSession(db, account.user.id, { now: NOW });
		return { userId: account.user.id, token: issued.token };
	};
	const user = await signIn(subject);
	const upload = async (body: unknown, token = user.token) => {
		const response = await app.request(
			"/v1/sync/workouts",
			{ method: "POST", headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, body: JSON.stringify(body) },
			env,
		);
		return { status: response.status, body: (await response.json()) as Body };
	};
	const pull = async (token = user.token) => {
		const response = await app.request("/v1/sync/workouts?since=0", { headers: { authorization: `Bearer ${token}` } }, env);
		return (await response.json()) as { revisionVersion?: number; sessions: Record<string, unknown>[]; stepResults: Record<string, unknown>[] };
	};
	return { db, user, signIn, upload, pull };
}

const session = (id: string, extra: Record<string, unknown> = {}) => ({
	id, startedAt: NOW - 3600, endedAt: NOW - 1800, title: "Push", status: "completed", ...extra,
});
const result = (id: string, sessionId: string, extra: Record<string, unknown> = {}) => ({
	id, sessionId, exerciseName: "Bench Press", orderIndex: 0, reps: 8, weightKg: 60, completedAt: NOW - 3000,
	setIndex: 0, done: true, ...extra,
});

describe("conditional writes", () => {
	it("creates a new record with a null base and reports its revision", async () => {
		const { upload, pull } = await setup();
		const { status, body } = await upload({ sessions: [session("s1", { baseChangeSeq: null })], stepResults: [result("r1", "s1", { baseChangeSeq: null })] });
		expect(status).toBe(200);
		expect(body.revisionVersion).toBe(1);
		expect(body.setMetadataVersion).toBe(1);
		expect(body.accepted.sessions).toEqual([{ id: "s1", changeSeq: body.changeSeq }]);
		expect(body.accepted.stepResults).toEqual([{ id: "r1", changeSeq: body.changeSeq }]);
		expect(body.conflicts).toEqual({ sessions: [], stepResults: [] });
		expect((await pull()).revisionVersion).toBe(1);
	});

	it("applies an edit based on the current revision", async () => {
		const { upload, pull } = await setup();
		const first = await upload({ sessions: [session("s1", { baseChangeSeq: null })], stepResults: [result("r1", "s1", { baseChangeSeq: null })] });
		const rev = first.body.accepted.stepResults[0]!.changeSeq;
		const second = await upload({ stepResults: [result("r1", "s1", { reps: 10, baseChangeSeq: rev })] });
		expect(second.body.accepted.stepResults).toEqual([{ id: "r1", changeSeq: second.body.changeSeq }]);
		expect(second.body.changeSeq).toBeGreaterThan(rev);
		expect((await pull()).stepResults[0]!.reps).toBe(10);
	});

	it("refuses an edit based on an old revision, keeps the newer record, and returns it", async () => {
		const { upload, pull } = await setup();
		const first = await upload({ sessions: [session("s1", { baseChangeSeq: null })], stepResults: [result("r1", "s1", { baseChangeSeq: null })] });
		const old = first.body.accepted.stepResults[0]!.changeSeq;
		const newer = await upload({ stepResults: [result("r1", "s1", { reps: 12, baseChangeSeq: old })] });
		const stale = await upload({ stepResults: [result("r1", "s1", { reps: 5, memo: "offline", baseChangeSeq: old })] });
		expect(stale.status).toBe(200);
		expect(stale.body.accepted.stepResults).toEqual([]);
		expect(stale.body.conflicts.stepResults).toHaveLength(1);
		expect(stale.body.conflicts.stepResults[0]!.server).toMatchObject({ id: "r1", reps: 12, changeSeq: newer.body.changeSeq, deleted: false });
		// Nothing was written, so the sequence did not move.
		expect(stale.body.changeSeq).toBe(newer.body.changeSeq);
		expect((await pull()).stepResults[0]!).toMatchObject({ reps: 12, memo: null });
	});

	it("refuses a null base when the record already exists with other content", async () => {
		const { upload } = await setup();
		await upload({ sessions: [session("s1", { baseChangeSeq: null })] });
		const again = await upload({ sessions: [session("s1", { title: "Other device", baseChangeSeq: null })] });
		expect(again.body.conflicts.sessions[0]!).toMatchObject({ id: "s1", server: { title: "Push" } });
	});

	it("accepts a retry after a lost response without writing or duplicating", async () => {
		const { db, user, upload, pull } = await setup();
		const body = { sessions: [session("s1", { baseChangeSeq: null })], stepResults: [result("r1", "s1", { baseChangeSeq: null })] };
		const first = await upload(body);
		const retry = await upload(body);
		expect(retry.body.conflicts).toEqual({ sessions: [], stepResults: [] });
		expect(retry.body.accepted.stepResults).toEqual([{ id: "r1", changeSeq: first.body.changeSeq }]);
		expect(await currentChangeSeq(db, user.userId)).toBe(first.body.changeSeq);
		expect((await pull()).stepResults).toHaveLength(1);
		expect(await db.count("step_results")).toBe(1);
		// An edit retried after its response was lost also converges.
		const edit = { stepResults: [result("r1", "s1", { reps: 9, baseChangeSeq: first.body.changeSeq })] };
		const applied = await upload(edit);
		const replay = await upload(edit);
		expect(replay.body.accepted.stepResults).toEqual([{ id: "r1", changeSeq: applied.body.changeSeq }]);
	});

	it("never revives a tombstone, whatever the base", async () => {
		const { upload, pull } = await setup();
		const first = await upload({ sessions: [session("s1", { baseChangeSeq: null })], stepResults: [result("r1", "s1", { baseChangeSeq: null })] });
		const rev = first.body.changeSeq;
		const del = await upload({ stepResults: [result("r1", "s1", { deleted: true, baseChangeSeq: rev })] });
		expect(del.body.accepted.stepResults).toHaveLength(1);
		for (const base of [rev, del.body.changeSeq, null]) {
			const revive = await upload({ stepResults: [result("r1", "s1", { reps: 3, baseChangeSeq: base })] });
			expect(revive.status).toBe(200);
			expect(revive.body.conflicts.stepResults[0]!.server).toMatchObject({ id: "r1", deleted: true });
		}
		// Re-sending the delete is accepted as already done.
		const again = await upload({ stepResults: [result("r1", "s1", { deleted: true, baseChangeSeq: rev })] });
		expect(again.body.accepted.stepResults).toEqual([{ id: "r1", changeSeq: del.body.changeSeq }]);
		expect((await pull()).stepResults[0]!.deleted).toBe(true);
	});

	it("refuses a delete based on an old revision, so a newer edit is not erased", async () => {
		const { upload, pull } = await setup();
		const first = await upload({ sessions: [session("s1", { baseChangeSeq: null })], stepResults: [result("r1", "s1", { baseChangeSeq: null })] });
		await upload({ stepResults: [result("r1", "s1", { reps: 11, baseChangeSeq: first.body.changeSeq })] });
		const del = await upload({ stepResults: [result("r1", "s1", { deleted: true, baseChangeSeq: first.body.changeSeq })] });
		expect(del.body.conflicts.stepResults[0]!.server).toMatchObject({ reps: 11, deleted: false });
		expect((await pull()).stepResults[0]!.deleted).toBe(false);
	});

	it("applies the accepted records of an upload and reports only the conflicting one", async () => {
		const { upload, pull } = await setup();
		const first = await upload({ sessions: [session("s1", { baseChangeSeq: null })], stepResults: [result("r1", "s1", { baseChangeSeq: null }), result("r2", "s1", { setIndex: 1, baseChangeSeq: null })] });
		await upload({ stepResults: [result("r1", "s1", { reps: 20, baseChangeSeq: first.body.changeSeq })] });
		const mixed = await upload({ stepResults: [result("r1", "s1", { reps: 1, baseChangeSeq: first.body.changeSeq }), result("r2", "s1", { setIndex: 1, reps: 7, baseChangeSeq: first.body.changeSeq })] });
		expect(mixed.body.accepted.stepResults.map((row) => row.id)).toEqual(["r2"]);
		expect(mixed.body.conflicts.stepResults.map((row) => row.id)).toEqual(["r1"]);
		const rows = (await pull()).stepResults;
		expect(rows.find((row) => row.id === "r1")?.reps).toBe(20);
		expect(rows.find((row) => row.id === "r2")?.reps).toBe(7);
	});

	it("keeps absent metadata and clears explicit null on a conditional edit", async () => {
		const { upload, pull } = await setup();
		const first = await upload({ sessions: [session("s1", { baseChangeSeq: null })], stepResults: [result("r1", "s1", { memo: "keep", repsInReserve: 2, baseChangeSeq: null })] });
		const { memo: _m, repsInReserve: _r, ...withoutMeta } = result("r1", "s1", { reps: 6, repsInReserve: null, baseChangeSeq: first.body.changeSeq }) as Record<string, unknown>;
		await upload({ stepResults: [{ ...withoutMeta, repsInReserve: null }] });
		expect((await pull()).stepResults[0]!).toMatchObject({ reps: 6, memo: "keep", repsInReserve: null });
	});

	it("an absent field counts as unchanged when deciding a retry is a no-op", async () => {
		const { upload } = await setup();
		const first = await upload({ sessions: [session("s1", { baseChangeSeq: null })], stepResults: [result("r1", "s1", { memo: "x", baseChangeSeq: null })] });
		const { memo: _m, ...noMemo } = result("r1", "s1", { baseChangeSeq: null }) as Record<string, unknown>;
		const retry = await upload({ stepResults: [noMemo] });
		expect(retry.body.accepted.stepResults).toEqual([{ id: "r1", changeSeq: first.body.changeSeq }]);
	});

	it("an upload without baseChangeSeq is still written unconditionally (older clients)", async () => {
		const { upload, pull } = await setup();
		const first = await upload({ sessions: [session("s1")], stepResults: [result("r1", "s1")] });
		const second = await upload({ stepResults: [result("r1", "s1", { reps: 4 })] });
		expect(second.status).toBe(200);
		expect(second.body.accepted.stepResults).toEqual([{ id: "r1", changeSeq: second.body.changeSeq }]);
		expect(second.body.changeSeq).toBeGreaterThan(first.body.changeSeq);
		expect((await pull()).stepResults[0]!.reps).toBe(4);
		// …and its tombstone refusal is unchanged: the whole upload is 409.
		await upload({ stepResults: [result("r1", "s1", { deleted: true })] });
		expect((await upload({ stepResults: [result("r1", "s1")] })).status).toBe(409);
	});

	it("keeps users apart: another user's null base creates their own row", async () => {
		const { upload, pull, signIn } = await setup();
		await upload({ sessions: [session("s1", { baseChangeSeq: null })] });
		const other = await signIn("apple-sub-other");
		const theirs = await upload({ sessions: [session("s1", { title: "Mine", baseChangeSeq: null })] }, other.token);
		expect(theirs.body.conflicts.sessions).toEqual([]);
		expect((await pull()).sessions[0]!.title).toBe("Push");
		expect((await pull(other.token)).sessions[0]!.title).toBe("Mine");
		// And a conflict never reveals another user's row.
		const probe = await upload({ sessions: [session("s1", { title: "probe", baseChangeSeq: 999 })] }, other.token);
		expect(probe.body.conflicts.sessions[0]!.server).toMatchObject({ title: "Mine" });
	});

	it("a guard that fails inside the batch is a conflict, never reported as accepted", async () => {
		const { db, user, upload } = await setup();
		const first = await upload({ sessions: [session("s1", { baseChangeSeq: null })], stepResults: [result("r1", "s1", { baseChangeSeq: null })] });
		// Another upload lands between this request's preflight and its batch.
		const racing: SqlDatabase = {
			prepare: (sql: string) => db.prepare(sql),
			batch: async <T>(statements: SqlStatement[]) => {
				await uploadWorkoutData(db, user.userId, { sessions: [], stepResults: [result("r1", "s1", { reps: 30 })] }, NOW);
				return db.batch<T>(statements);
			},
		};
		const outcome = await uploadWorkoutData(racing, user.userId, {
			sessions: [],
			stepResults: [result("r1", "s1", { reps: 2, baseChangeSeq: first.body.changeSeq })],
		}, NOW);
		expect(outcome.accepted.stepResults).toEqual([]);
		expect(outcome.conflicts.stepResults[0]!.server).toMatchObject({ reps: 30 });
		const stored = await db.prepare("SELECT reps FROM step_results WHERE id = 'r1'").first<{ reps: number }>();
		expect(stored?.reps).toBe(30);
	});

	it("holds back the step results of a refused session the server does not have", async () => {
		const { upload, pull } = await setup();
		const refused = await upload({
			sessions: [session("gone", { baseChangeSeq: 7 })],
			stepResults: [result("r1", "gone", { baseChangeSeq: null }), result("r2", "gone")],
		});
		expect(refused.status).toBe(200);
		expect(refused.body.conflicts.sessions).toEqual([{ id: "gone", server: null }]);
		expect(refused.body.conflicts.stepResults.map((row) => row.id).sort()).toEqual(["r1", "r2"]);
		expect((await pull()).stepResults).toEqual([]);
	});

	it("refuses a negative or fractional base", async () => {
		const { upload } = await setup();
		expect((await upload({ sessions: [session("s1", { baseChangeSeq: -1 })] })).status).toBe(400);
		expect((await upload({ sessions: [session("s1", { baseChangeSeq: 1.5 })] })).status).toBe(400);
	});
});

describe("SYNC_REQUIRE_REVISION", () => {
	const S = "00000000-0000-4000-8000-0000000000a1";
	const R = "00000000-0000-4000-8000-0000000000b1";

	it("is off by default: an upload without revisions is still written", async () => {
		const { upload, pull } = await setup("apple-sub-req-off");
		const res = await upload({ sessions: [session(S)], stepResults: [result(R, S)] });
		expect(res.status).toBe(200);
		expect(res.body.revisionRequired).toBe(false);
		expect((await pull()).stepResults).toHaveLength(1);
	});

	it("when on, refuses a record without baseChangeSeq and writes nothing", async () => {
		const { upload, pull } = await setup("apple-sub-req-on", { SYNC_REQUIRE_REVISION: "true" });
		const res = await upload({
			sessions: [{ ...session(S), baseChangeSeq: null }],
			stepResults: [result(R, S)],
		});
		expect(res.status).toBe(409);
		expect(res.body.error?.code).toBe("revision_required");
		const after = await pull();
		expect(after.sessions).toHaveLength(0);
		expect(after.stepResults).toHaveLength(0);
	});

	it("when on, accepts conditional records and the empty capability probe", async () => {
		const { upload } = await setup("apple-sub-req-ok", { SYNC_REQUIRE_REVISION: "true" });
		const probe = await upload({ sessions: [], stepResults: [] });
		expect(probe.status).toBe(200);
		expect(probe.body.revisionRequired).toBe(true);
		const res = await upload({
			sessions: [{ ...session(S), baseChangeSeq: null }],
			stepResults: [{ ...result(R, S), baseChangeSeq: null }],
		});
		expect(res.status).toBe(200);
		expect(res.body.accepted.stepResults).toHaveLength(1);
	});

	it("only the exact value turns it on", async () => {
		const { upload } = await setup("apple-sub-req-1", { SYNC_REQUIRE_REVISION: "1" });
		const res = await upload({ sessions: [session(S)], stepResults: [] });
		expect(res.status).toBe(200);
	});
});
