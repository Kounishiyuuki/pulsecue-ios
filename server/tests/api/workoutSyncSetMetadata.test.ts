import { readFileSync, readdirSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { fileURLToPath } from "node:url";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { findOrCreateAccountForIdentity } from "../../src/api/db/accounts";
import { createSession } from "../../src/api/db/sessions";
import { currentChangeSeq } from "../../src/api/db/workoutSync";
import { requireSession } from "../../src/api/middleware/requireSession";
import { handlePullWorkouts, makeUploadWorkoutsHandler } from "../../src/api/routes/syncWorkouts";
import type { AuthedEnv } from "../../src/api/types";
import { type TestDatabase, createTestDatabase } from "./support/sqliteD1";

// Set metadata on step results (0007): #250 duration, #256 RIR, #263 set
// type and drop parent, #300 superset as recorded.

const NOW = 1_800_000_100;

async function signedIn(db: TestDatabase, subject = "apple-sub-meta") {
	const account = await findOrCreateAccountForIdentity(db, { provider: "apple", subject }, NOW);
	const issued = await createSession(db, account.user.id, { now: NOW });
	return { userId: account.user.id, token: issued.token };
}

function makeApp(db: TestDatabase) {
	const app = new Hono<AuthedEnv>();
	app.post("/v1/sync/workouts", requireSession({ now: () => NOW }), makeUploadWorkoutsHandler({ now: () => NOW }));
	app.get("/v1/sync/workouts", requireSession({ now: () => NOW }), handlePullWorkouts);
	const env = { DB: db } as unknown as AuthedEnv["Bindings"];
	return {
		upload: (token: string, body: unknown) =>
			app.request(
				"/v1/sync/workouts",
				{
					method: "POST",
					headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
					body: JSON.stringify(body),
				},
				env,
			),
		pull: async (token: string, since = 0) => {
			const response = await app.request(
				`/v1/sync/workouts?since=${since}`,
				{ method: "GET", headers: { authorization: `Bearer ${token}` } },
				env,
			);
			expect(response.status).toBe(200);
			return (await response.json()) as {
				setMetadataVersion?: number;
				stepResults: Array<Record<string, unknown>>;
			};
		},
	};
}

const session = (id: string) => ({ id, startedAt: NOW - 3600, endedAt: NOW - 1800, title: "Push" });

/** A step result as a client that predates 0007 sends it. */
const legacyResult = (id: string, sessionId: string, order = 0) => ({
	id,
	sessionId,
	exerciseName: "Bench Press",
	orderIndex: order,
	reps: 8,
	weightKg: 60,
	completedAt: NOW - 3000,
});

const fullResult = (id: string, sessionId: string, extra: Record<string, unknown> = {}) => ({
	...legacyResult(id, sessionId),
	durationSeconds: null,
	repsInReserve: 2,
	setType: "warmup",
	dropParentResultId: null,
	supersetGroupIdAtExecution: "group-a",
	supersetPositionAtExecution: 1,
	...extra,
});

const byId = (rows: Array<Record<string, unknown>>, id: string) => rows.find((row) => row.id === id);

describe("set metadata round trip", () => {
	it("stores and returns every field, and says the server keeps them", async () => {
		const db = await createTestDatabase();
		const { token } = await signedIn(db);
		const api = makeApp(db);
		const recorded = {
			id: "s1",
			startedAt: NOW - 3600,
			endedAt: NOW - 1800,
			title: "Push",
			routineId: "routine-1",
			dayDate: NOW - 7200,
			status: "completed",
			totalSeconds: 1800,
		};
		const identity = { stepId: "step-1", plannedSetsAtExecution: 3, exerciseIdAtExecution: "bench_press" };
		const upload = await api.upload(token, {
			sessions: [recorded],
			stepResults: [
				fullResult("w", "s1", { ...identity, setIndex: 0, done: false, memo: "skipped", setType: "warmup" }),
				fullResult("r1", "s1", { ...identity, setIndex: 1, done: true, memo: null, setType: null }),
				fullResult("r2", "s1", {
					...identity,
					setIndex: 3,
					done: true,
					setType: "drop",
					dropParentResultId: "r1",
					repsInReserve: 0,
					supersetPositionAtExecution: 0,
					durationSeconds: 0,
				}),
			],
		});
		expect(upload.status).toBe(200);
		expect(((await upload.json()) as { setMetadataVersion: number }).setMetadataVersion).toBe(1);

		const page = (await api.pull(token)) as Awaited<ReturnType<ReturnType<typeof makeApp>["pull"]>> & {
			sessions: Array<Record<string, unknown>>;
		};
		expect(page.setMetadataVersion).toBe(1);
		expect(page.sessions[0]).toMatchObject(recorded);
		expect(byId(page.stepResults, "w")).toMatchObject({
			...identity,
			setIndex: 0,
			done: false,
			memo: "skipped",
			setType: "warmup",
			repsInReserve: 2,
			supersetGroupIdAtExecution: "group-a",
			supersetPositionAtExecution: 1,
			durationSeconds: null,
		});
		expect(byId(page.stepResults, "r1")).toMatchObject({ setIndex: 1, done: true, memo: null, setType: null });
		// 0 is a value, not "none".
		expect(byId(page.stepResults, "r2")).toMatchObject({
			setIndex: 3,
			repsInReserve: 0,
			setType: "drop",
			dropParentResultId: "r1",
			supersetPositionAtExecution: 0,
			durationSeconds: 0,
		});
		db.close();
	});

	it("keeps a set type it does not know, as sent", async () => {
		const db = await createTestDatabase();
		const { token } = await signedIn(db);
		const api = makeApp(db);
		expect(
			(await api.upload(token, { sessions: [session("s1")], stepResults: [fullResult("r1", "s1", { setType: "tempo_set" })] }))
				.status,
		).toBe(200);
		expect(byId((await api.pull(token)).stepResults, "r1")?.setType).toBe("tempo_set");
		db.close();
	});

	it("returns rows written before 0007 with every field null", async () => {
		const db = await createTestDatabase();
		const { token } = await signedIn(db);
		const api = makeApp(db);
		await api.upload(token, { sessions: [session("s1")], stepResults: [legacyResult("r1", "s1")] });
		expect(byId((await api.pull(token)).stepResults, "r1")).toMatchObject({
			repsInReserve: null,
			setType: null,
			dropParentResultId: null,
			supersetGroupIdAtExecution: null,
			supersetPositionAtExecution: null,
		});
		db.close();
	});
});

describe("absent is not null", () => {
	it("an older client's update keeps every metadata field", async () => {
		const db = await createTestDatabase();
		const { token } = await signedIn(db);
		const api = makeApp(db);
		await api.upload(token, {
			sessions: [session("s1")],
			stepResults: [fullResult("p", "s1", { setType: null }), fullResult("r1", "s1", { setType: "drop", dropParentResultId: "p" })],
		});
		// The older client edits reps and knows nothing else.
		const update = await api.upload(token, { sessions: [], stepResults: [{ ...legacyResult("r1", "s1"), reps: 5 }] });
		expect(update.status).toBe(200);
		expect(byId((await api.pull(token)).stepResults, "r1")).toMatchObject({
			reps: 5,
			repsInReserve: 2,
			setType: "drop",
			dropParentResultId: "p",
			supersetGroupIdAtExecution: "group-a",
			supersetPositionAtExecution: 1,
		});
		db.close();
	});

	it("an explicit null clears just that field", async () => {
		const db = await createTestDatabase();
		const { token } = await signedIn(db);
		const api = makeApp(db);
		await api.upload(token, { sessions: [session("s1")], stepResults: [fullResult("r1", "s1")] });
		await api.upload(token, {
			sessions: [],
			stepResults: [{ ...legacyResult("r1", "s1"), repsInReserve: null, setType: null }],
		});
		expect(byId((await api.pull(token)).stepResults, "r1")).toMatchObject({
			repsInReserve: null,
			setType: null,
			supersetGroupIdAtExecution: "group-a",
			supersetPositionAtExecution: 1,
		});
		db.close();
	});

	it("a retry of the same upload changes nothing and adds no row", async () => {
		const db = await createTestDatabase();
		const { token, userId } = await signedIn(db);
		const api = makeApp(db);
		const body = {
			sessions: [session("s1")],
			stepResults: [fullResult("p", "s1", { setType: null }), fullResult("d", "s1", { setType: "drop", dropParentResultId: "p" })],
		};
		expect((await api.upload(token, body)).status).toBe(200);
		expect((await api.upload(token, body)).status).toBe(200);
		const page = await api.pull(token);
		expect(page.stepResults.filter((row) => row.id === "d")).toHaveLength(1);
		expect(page.stepResults).toHaveLength(2);
		expect(await currentChangeSeq(db, userId)).toBe(2);
		db.close();
	});
});

describe("session fields", () => {
	it("an older client's session update keeps routine, day, status and time", async () => {
		const db = await createTestDatabase();
		const { token } = await signedIn(db);
		const api = makeApp(db);
		const full = { ...session("s1"), routineId: "r", dayDate: NOW, status: "abandoned", totalSeconds: 60 };
		await api.upload(token, { sessions: [full], stepResults: [] });
		await api.upload(token, { sessions: [{ ...session("s1"), title: "Renamed" }], stepResults: [] });
		const page = (await api.pull(token)) as unknown as { sessions: Array<Record<string, unknown>> };
		expect(page.sessions[0]).toMatchObject({ title: "Renamed", routineId: "r", dayDate: NOW, status: "abandoned", totalSeconds: 60 });
		db.close();
	});
});

describe("refusing values the app cannot have recorded", () => {
	const cases: Array<[string, Record<string, unknown>]> = [
		["RIR above 4", { repsInReserve: 5 }],
		["negative RIR", { repsInReserve: -1 }],
		["fractional RIR", { repsInReserve: 1.5 }],
		["empty set type", { setType: "" }],
		["set type with spaces", { setType: "Warm up" }],
		["over-long set type", { setType: "a".repeat(33) }],
		["negative superset position", { supersetPositionAtExecution: -1 }],
		["over-long group id", { supersetGroupIdAtExecution: "g".repeat(65) }],
		["over-long drop parent", { dropParentResultId: "p".repeat(65) }],
		["negative set index", { setIndex: -1 }],
		["non-boolean done", { done: 1 }],
		["over-long memo", { memo: "m".repeat(2001) }],
	];
	for (const [name, extra] of cases) {
		it(`refuses ${name} and writes nothing`, async () => {
			const db = await createTestDatabase();
			const { token, userId } = await signedIn(db);
			const api = makeApp(db);
			const response = await api.upload(token, { sessions: [session("s1")], stepResults: [fullResult("r1", "s1", extra)] });
			expect(response.status).toBe(400);
			expect(await currentChangeSeq(db, userId)).toBe(0);
			db.close();
		});
	}
});

describe("drop parents", () => {
	it("refuses a drop that is its own parent", async () => {
		const db = await createTestDatabase();
		const { token, userId } = await signedIn(db);
		const response = await makeApp(db).upload(token, {
			sessions: [session("s1")],
			stepResults: [fullResult("d", "s1", { setType: "drop", dropParentResultId: "d" })],
		});
		expect(response.status).toBe(400);
		expect(await currentChangeSeq(db, userId)).toBe(0);
		db.close();
	});

	it("refuses a parent in another session of the same upload, writing nothing", async () => {
		const db = await createTestDatabase();
		const { token, userId } = await signedIn(db);
		const response = await makeApp(db).upload(token, {
			sessions: [session("s1"), session("s2")],
			stepResults: [fullResult("p", "s1", { setType: null }), fullResult("d", "s2", { setType: "drop", dropParentResultId: "p" })],
		});
		expect(response.status).toBe(400);
		expect(await currentChangeSeq(db, userId)).toBe(0);
		db.close();
	});

	it("refuses a parent already stored in another session", async () => {
		const db = await createTestDatabase();
		const { token } = await signedIn(db);
		const api = makeApp(db);
		await api.upload(token, { sessions: [session("s1"), session("s2")], stepResults: [fullResult("p", "s1", { setType: null })] });
		const response = await api.upload(token, {
			sessions: [],
			stepResults: [fullResult("d", "s2", { setType: "drop", dropParentResultId: "p" })],
		});
		expect(response.status).toBe(400);
		expect(byId((await api.pull(token)).stepResults, "d")).toBeUndefined();
		db.close();
	});

	it("refuses a parent in another step of the same session", async () => {
		const db = await createTestDatabase();
		const { token, userId } = await signedIn(db);
		const response = await makeApp(db).upload(token, {
			sessions: [session("s1")],
			stepResults: [
				fullResult("p", "s1", { setType: null, stepId: "step-a" }),
				fullResult("d", "s1", { setType: "drop", dropParentResultId: "p", stepId: "step-b" }),
			],
		});
		expect(response.status).toBe(400);
		expect(await currentChangeSeq(db, userId)).toBe(0);
		db.close();
	});

	for (const type of ["warmup", "drop"]) {
		it(`refuses a ${type} set as a parent, so no chain or cycle forms`, async () => {
			const db = await createTestDatabase();
			const { token } = await signedIn(db);
			const api = makeApp(db);
			await api.upload(token, { sessions: [session("s1")], stepResults: [fullResult("p", "s1", { setType: type })] });
			const response = await api.upload(token, {
				sessions: [],
				stepResults: [fullResult("d", "s1", { setType: "drop", dropParentResultId: "p" })],
			});
			expect(response.status).toBe(400);
			db.close();
		});
	}

	it("refuses two drops naming each other", async () => {
		const db = await createTestDatabase();
		const { token, userId } = await signedIn(db);
		const response = await makeApp(db).upload(token, {
			sessions: [session("s1")],
			stepResults: [
				fullResult("a", "s1", { setType: "drop", dropParentResultId: "b" }),
				fullResult("b", "s1", { setType: "drop", dropParentResultId: "a" }),
			],
		});
		expect(response.status).toBe(400);
		expect(await currentChangeSeq(db, userId)).toBe(0);
		db.close();
	});

	it("accepts a drop whose parent is already deleted, keeping the link as sent", async () => {
		const db = await createTestDatabase();
		const { token } = await signedIn(db);
		const api = makeApp(db);
		await api.upload(token, { sessions: [session("s1")], stepResults: [fullResult("p", "s1", { setType: null })] });
		await api.upload(token, { sessions: [], stepResults: [{ ...legacyResult("p", "s1"), deleted: true }] });
		const response = await api.upload(token, {
			sessions: [],
			stepResults: [fullResult("d", "s1", { setType: "drop", dropParentResultId: "p" })],
		});
		// Stored as sent; the app reads a deleted parent as an invalid link
		// and never moves the drop to another set.
		expect(response.status).toBe(200);
		expect(byId((await api.pull(token)).stepResults, "d")?.dropParentResultId).toBe("p");
		db.close();
	});

	it("accepts a drop that arrives before its parent, and keeps the link", async () => {
		const db = await createTestDatabase();
		const { token } = await signedIn(db);
		const api = makeApp(db);
		expect(
			(
				await api.upload(token, {
					sessions: [session("s1")],
					stepResults: [fullResult("d", "s1", { setType: "drop", dropParentResultId: "p" })],
				})
			).status,
		).toBe(200);
		expect((await api.upload(token, { sessions: [], stepResults: [fullResult("p", "s1", { setType: null })] })).status).toBe(200);
		expect(byId((await api.pull(token)).stepResults, "d")?.dropParentResultId).toBe("p");
		db.close();
	});

	it("never links to another user's set of the same id", async () => {
		const db = await createTestDatabase();
		const a = await signedIn(db, "apple-a");
		const b = await signedIn(db, "apple-b");
		const api = makeApp(db);
		// B owns a "p" in a session called "s1"; A's drop names "p" in A's own
		// "s2". B's row is not A's, so it neither refuses nor joins A's drop.
		await api.upload(b.token, { sessions: [session("s1")], stepResults: [fullResult("p", "s1", { setType: null })] });
		const response = await api.upload(a.token, {
			sessions: [session("s2")],
			stepResults: [fullResult("d", "s2", { setType: "drop", dropParentResultId: "p" })],
		});
		expect(response.status).toBe(200);
		expect((await api.pull(b.token)).stepResults.map((row) => row.id)).toEqual(["p"]);
		expect(byId((await api.pull(a.token)).stepResults, "d")?.dropParentResultId).toBe("p");
		db.close();
	});

	it("keeps a drop and its link when its parent is deleted", async () => {
		const db = await createTestDatabase();
		const { token } = await signedIn(db);
		const api = makeApp(db);
		await api.upload(token, {
			sessions: [session("s1")],
			stepResults: [fullResult("p", "s1", { setType: null }), fullResult("d", "s1", { setType: "drop", dropParentResultId: "p" })],
		});
		await api.upload(token, { sessions: [], stepResults: [{ ...legacyResult("p", "s1"), deleted: true }] });
		const page = await api.pull(token);
		expect(byId(page.stepResults, "p")?.deleted).toBe(true);
		expect(byId(page.stepResults, "d")).toMatchObject({ deleted: false, dropParentResultId: "p" });
		db.close();
	});
});

describe("0007 on a database that already has data", () => {
	const directory = fileURLToPath(new URL("../../migrations/", import.meta.url).href);
	const files = readdirSync(directory).filter((name) => name.endsWith(".sql")).sort();
	const apply = (db: DatabaseSync, names: string[]) => {
		for (const name of names) db.exec(readFileSync(`${directory}/${name}`, "utf8"));
	};

	it("keeps every row, id, value and count, and reads the new fields as null", () => {
		const before = files.filter((name) => name < "0007");
		expect(files).toContain("0007_workout_record_fields.sql");
		const db = new DatabaseSync(":memory:");
		db.exec("PRAGMA foreign_keys = ON");
		apply(db, before);
		db.exec(`INSERT INTO users (id, created_at, updated_at) VALUES ('u1', 1, 1)`);
		db.exec(
			`INSERT INTO workout_sessions (id, user_id, started_at, change_seq, updated_at) VALUES ('s1', 'u1', 1, 1, 1)`,
		);
		db.exec(
			`INSERT INTO step_results (id, user_id, session_id, exercise_name, order_index, reps, weight_kg,
			   duration_seconds, completed_at, change_seq, updated_at)
			 VALUES ('r1', 'u1', 's1', 'Bench', 0, 8, 60, 45, 2, 1, 1)`,
		);
		const snapshot = (sql: string) => db.prepare(sql).all().map((row) => ({ ...row }));
		const rowsBefore = snapshot(
			`SELECT id, user_id, session_id, reps, weight_kg, duration_seconds FROM step_results`,
		);
		const usageBefore = snapshot(`SELECT * FROM user_storage_usage`);

		apply(db, files.filter((name) => name.startsWith("0007")));

		expect(
			snapshot(`SELECT id, user_id, session_id, reps, weight_kg, duration_seconds FROM step_results`),
		).toEqual(rowsBefore);
		expect(snapshot(`SELECT * FROM user_storage_usage`)).toEqual(usageBefore);
		expect(
			snapshot(
				`SELECT reps_in_reserve, set_type, drop_parent_result_id, superset_group_id, superset_position FROM step_results`,
			),
		).toEqual([
			{
				reps_in_reserve: null,
				set_type: null,
				drop_parent_result_id: null,
				superset_group_id: null,
				superset_position: null,
			},
		]);
		// The columns refuse what the API refuses, even without the API.
		expect(() => db.exec(`UPDATE step_results SET reps_in_reserve = 5`)).toThrow();
		expect(() => db.exec(`UPDATE step_results SET superset_position = -1`)).toThrow();
		db.close();
	});
});
