/**
 * The `SYNC_PAUSED` stop switch, through the real Worker router so the
 * assertions cover the middleware order production mounts.
 */

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import worker from "../../src/api/index";
import { findOrCreateAccountForIdentity } from "../../src/api/db/accounts";
import { createSession } from "../../src/api/db/sessions";
import type { ApiEnv } from "../../src/api/types";
import { type FakeRateLimiters, fakeRateLimiters } from "./support/rateLimiters";
import { type TestDatabase, createTestDatabase } from "./support/sqliteD1";

const NOW = Math.floor(Date.now() / 1000);

let db: TestDatabase;
let token: string;
let limiters: FakeRateLimiters;

function env(paused?: string): ApiEnv {
	return {
		DB: db as unknown as D1Database,
		...limiters.bindings,
		SYNC_ACCESS: "everyone",
		SYNC_PAUSED: paused,
	};
}

function send(path: string, method: string, paused?: string, body?: unknown, auth = true) {
	return worker.fetch(
		new Request(`https://api.test${path}`, {
			method,
			headers: {
				...(auth ? { authorization: `Bearer ${token}` } : {}),
				"content-type": "application/json",
				"cf-connecting-ip": "203.0.113.1",
			},
			body: body === undefined ? undefined : JSON.stringify(body),
		}),
		env(paused),
		{} as ExecutionContext,
	);
}

const upload = {
	sessions: [{ id: "s1", startedAt: NOW - 3600, endedAt: NOW - 1800, title: "Push day" }],
	stepResults: [],
};

beforeEach(async () => {
	db = await createTestDatabase();
	const account = await findOrCreateAccountForIdentity(
		db,
		{ provider: "apple", subject: "sync-paused-sub" },
		NOW,
	);
	token = (await createSession(db, account.user.id)).token;
	db.resetRecording();
	limiters = fakeRateLimiters();
	vi.spyOn(console, "warn").mockImplementation(() => {});
});

afterEach(() => {
	vi.restoreAllMocks();
	db.close();
});

async function expectPaused(res: Response) {
	expect(res.status).toBe(503);
	expect(res.headers.get("retry-after")).toBe("300");
	const body = (await res.json()) as { error: { code: string } };
	expect(body.error.code).toBe("sync_paused");
	// Nothing was read or written, and no rate-limit token was spent.
	expect(db.recorded()).toHaveLength(0);
	expect(limiters.calls).toHaveLength(0);
}

describe("SYNC_PAUSED=true", () => {
	it("refuses an upload without touching the database", async () => {
		await expectPaused(await send("/v1/sync/workouts", "POST", "true", upload));
	});

	it("refuses a pull without touching the database", async () => {
		await expectPaused(await send("/v1/sync/workouts?since=0", "GET", "true"));
	});

	it("covers every route under /v1/sync, including ones added later", async () => {
		await expectPaused(await send("/v1/sync/routines?since=0", "GET", "true"));
	});

	it("answers the same to an unauthenticated caller, with no session lookup", async () => {
		await expectPaused(await send("/v1/sync/workouts?since=0", "GET", "true", undefined, false));
	});

	it("leaves the account routes working", async () => {
		const res = await send("/v1/me", "GET", "true");
		expect(res.status).toBe(200);
	});
});

describe("SYNC_PAUSED unset or not exactly true", () => {
	it.each([undefined, "false", "", "TRUE", "1"])("keeps sync running for %s", async (value) => {
		const res = await send("/v1/sync/workouts?since=0", "GET", value);
		expect(res.status).toBe(200);
	});

	it("still requires a session", async () => {
		const res = await send("/v1/sync/workouts?since=0", "GET", undefined, undefined, false);
		expect(res.status).toBe(401);
	});
});

describe("pausing and resuming", () => {
	it("keeps no trace of a paused upload and accepts the same upload after resuming", async () => {
		await expectPaused(await send("/v1/sync/workouts", "POST", "true", upload));

		const before = await send("/v1/sync/workouts?since=0", "GET");
		const empty = (await before.json()) as {
			sessions: unknown[];
			changeSeq: number;
		};
		expect(empty.sessions).toHaveLength(0);
		expect(empty.changeSeq).toBe(0);

		const accepted = await send("/v1/sync/workouts", "POST", undefined, upload);
		expect(accepted.status).toBe(200);
		const after = await send("/v1/sync/workouts?since=0", "GET");
		const pulled = (await after.json()) as {
			sessions: { id: string }[];
			changeSeq: number;
		};
		expect(pulled.sessions.map((s) => s.id)).toEqual(["s1"]);
		expect(pulled.changeSeq).toBe(1);
	});
});

describe("SYNC_ALLOWED_USER_IDS", () => {
	const SYNC_ROUTES = [
		{
			path: "/v1/sync/workouts",
			method: "POST",
			body: { sessions: [], stepResults: [] },
		},
		{ path: "/v1/sync/workouts?since=0", method: "GET" },
		{ path: "/v1/sync/routines", method: "POST", body: { routines: [] } },
		{ path: "/v1/sync/routines?since=0", method: "GET" },
	] as const;

	async function userId(): Promise<string> {
		const row = await db
			.prepare("SELECT user_id FROM sessions LIMIT 1")
			.first<{ user_id: string }>();
		return row!.user_id;
	}

	function sendAllowing(allowed: string | undefined, route: (typeof SYNC_ROUTES)[number]) {
		return worker.fetch(
			new Request(`https://api.test${route.path}`, {
				method: route.method,
				headers: {
					authorization: `Bearer ${token}`,
					"content-type": "application/json",
					"cf-connecting-ip": "203.0.113.1",
				},
				body: "body" in route ? JSON.stringify(route.body) : undefined,
			}),
			{ ...env(), SYNC_ACCESS: "allowlist", SYNC_ALLOWED_USER_IDS: allowed },
			{} as ExecutionContext,
		);
	}

	it.each(SYNC_ROUTES)("refuses $method $path for a user outside the list", async (route) => {
		const res = await sendAllowing("00000000-0000-4000-8000-000000000999", route);
		expect(res.status).toBe(503);
		expect(((await res.json()) as { error: { code: string } }).error.code).toBe("sync_paused");
		expect(limiters.callsTo("SYNC_USER_RATE_LIMITER")).toHaveLength(0);
		const writes = db
			.recorded()
			.filter(({ sql }) => /^\s*(INSERT|UPDATE|DELETE)/i.test(sql) && !/sessions/i.test(sql));
		expect(writes).toHaveLength(0);
	});

	it.each(SYNC_ROUTES)("lets a listed user through on $method $path", async (route) => {
		const res = await sendAllowing(
			` 00000000-0000-4000-8000-000000000999 , ${(await userId()).toUpperCase()} `,
			route,
		);
		expect(res.status).toBe(200);
	});

	it.each([undefined, "", "  ", ",", " , ", "not-a-uuid"])(
		"refuses everyone, the listed user included, when the value is %j",
		async (allowed) => {
			for (const route of SYNC_ROUTES) {
				const res = await sendAllowing(allowed, route);
				expect(res.status).toBe(503);
			}
		},
	);

	it("refuses everyone when one entry is malformed, even if the user is listed", async () => {
		const res = await sendAllowing(`${await userId()},,`, SYNC_ROUTES[1]);
		expect(res.status).toBe(503);
		const bad = await sendAllowing(`${await userId()}, x`, SYNC_ROUTES[0]);
		expect(bad.status).toBe(503);
	});

	it("matches the authenticated user, not an id the client sends", async () => {
		const other = "00000000-0000-4000-8000-000000000999";
		const res = await worker.fetch(
			new Request("https://api.test/v1/sync/workouts?since=0&userId=" + other, {
				headers: {
					authorization: `Bearer ${token}`,
					"x-user-id": other,
					"cf-connecting-ip": "203.0.113.1",
				},
			}),
			{ ...env(), SYNC_ACCESS: "allowlist", SYNC_ALLOWED_USER_IDS: other },
			{} as ExecutionContext,
		);
		expect(res.status).toBe(503);
	});

	it("SYNC_PAUSED stops a listed user too", async () => {
		const res = await worker.fetch(
			new Request("https://api.test/v1/sync/workouts?since=0", {
				headers: {
					authorization: `Bearer ${token}`,
					"cf-connecting-ip": "203.0.113.1",
				},
			}),
			{
				...env("true"),
				SYNC_ACCESS: "allowlist",
				SYNC_ALLOWED_USER_IDS: await userId(),
			},
			{} as ExecutionContext,
		);
		expect(res.status).toBe(503);
	});

	it("still answers 401 without a session, before the list is consulted", async () => {
		const res = await send("/v1/sync/workouts?since=0", "GET", undefined, undefined, false);
		expect(res.status).toBe(401);
	});
});

describe("SYNC_ACCESS", () => {
	const ROUTES = [
		{
			path: "/v1/sync/workouts",
			method: "POST",
			body: { sessions: [], stepResults: [] },
		},
		{ path: "/v1/sync/workouts?since=0", method: "GET" },
		{ path: "/v1/sync/routines", method: "POST", body: { routines: [] } },
		{ path: "/v1/sync/routines?since=0", method: "GET" },
	] as const;

	async function listedUser(): Promise<string> {
		const row = await db
			.prepare("SELECT user_id FROM sessions LIMIT 1")
			.first<{ user_id: string }>();
		return row!.user_id;
	}

	// Only the database and limiters: what a deploy that lost every sync
	// variable would leave behind.
	function bare(): ApiEnv {
		return { DB: db as unknown as D1Database, ...limiters.bindings };
	}

	function sendWith(vars: Partial<ApiEnv>, route: (typeof ROUTES)[number]) {
		return worker.fetch(
			new Request(`https://api.test${route.path}`, {
				method: route.method,
				headers: {
					authorization: `Bearer ${token}`,
					"content-type": "application/json",
					"cf-connecting-ip": "203.0.113.1",
				},
				body: "body" in route ? JSON.stringify(route.body) : undefined,
			}),
			{ ...bare(), ...vars },
			{} as ExecutionContext,
		);
	}

	async function expectRefusedEverywhere(vars: Partial<ApiEnv>) {
		for (const route of ROUTES) {
			const res = await sendWith(vars, route);
			expect(res.status, `${route.method} ${route.path}`).toBe(503);
			expect(((await res.json()) as { error: { code: string } }).error.code).toBe("sync_paused");
		}
		expect(limiters.callsTo("SYNC_USER_RATE_LIMITER")).toHaveLength(0);
		const writes = db
			.recorded()
			.filter(({ sql }) => /^\s*(INSERT|UPDATE|DELETE)/i.test(sql) && !/sessions/i.test(sql));
		expect(writes).toHaveLength(0);
	}

	it("refuses everyone when no sync variable is set at all", async () => {
		await expectRefusedEverywhere({});
	});

	it("refuses everyone when only the mode was lost and the list is still there", async () => {
		await expectRefusedEverywhere({
			SYNC_ALLOWED_USER_IDS: await listedUser(),
		});
	});

	it.each(["", " ", "Everyone", "EVERYONE", "all", "true", "allowlist ", "open"])(
		"refuses everyone for the unknown mode %j, a listed user included",
		async (mode) => {
			await expectRefusedEverywhere({
				SYNC_ACCESS: mode,
				SYNC_ALLOWED_USER_IDS: await listedUser(),
			});
		},
	);

	it("allowlist mode with the list deleted refuses everyone", async () => {
		await expectRefusedEverywhere({ SYNC_ACCESS: "allowlist" });
	});

	it("allowlist mode lets only the listed user through", async () => {
		const listed = await listedUser();
		for (const route of ROUTES) {
			expect(
				(await sendWith({ SYNC_ACCESS: "allowlist", SYNC_ALLOWED_USER_IDS: listed }, route)).status,
			).toBe(200);
		}
		db.resetRecording();
		limiters.calls.length = 0;
		await expectRefusedEverywhere({
			SYNC_ACCESS: "allowlist",
			SYNC_ALLOWED_USER_IDS: "00000000-0000-4000-8000-000000000999",
		});
	});

	it("everyone mode lets any signed-in user through", async () => {
		for (const route of ROUTES) {
			expect((await sendWith({ SYNC_ACCESS: "everyone" }, route)).status).toBe(200);
		}
	});

	it("everyone mode refuses everyone while a list is still set, since the intent is unclear", async () => {
		await expectRefusedEverywhere({
			SYNC_ACCESS: "everyone",
			SYNC_ALLOWED_USER_IDS: await listedUser(),
		});
	});

	it("SYNC_PAUSED stops everyone mode too", async () => {
		await expectPaused(await sendWith({ SYNC_ACCESS: "everyone", SYNC_PAUSED: "true" }, ROUTES[1]));
	});

	it("still answers 401 without a session in every mode", async () => {
		for (const mode of [undefined, "allowlist", "everyone"]) {
			const res = await worker.fetch(
				new Request("https://api.test/v1/sync/workouts?since=0", {
					headers: { "cf-connecting-ip": "203.0.113.1" },
				}),
				{ ...bare(), SYNC_ACCESS: mode },
				{} as ExecutionContext,
			);
			expect(res.status).toBe(401);
		}
	});

	it("leaves sign-in and account routes working when sync is refused", async () => {
		const res = await worker.fetch(
			new Request("https://api.test/v1/me", {
				headers: {
					authorization: `Bearer ${token}`,
					"cf-connecting-ip": "203.0.113.1",
				},
			}),
			bare(),
			{} as ExecutionContext,
		);
		expect(res.status).toBe(200);
	});
});
