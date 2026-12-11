/**
 * Operator stop switch for every `/v1/sync/*` route.
 *
 * With the Worker variable `SYNC_PAUSED` set to exactly `"true"`, pulls and
 * uploads answer `503 sync_paused` before the body is read, the session is
 * looked up, or a rate-limit token is spent — so a paused request cannot
 * write anything, partially or otherwise. Any other value, or none, leaves
 * sync untouched.
 *
 * Mounted on the `/v1/sync/*` prefix rather than per route, so a sync route
 * added later is covered without anyone remembering to add it. Sign-in,
 * `/v1/me`, logout and account deletion are outside the prefix and keep
 * working while sync is paused.
 *
 * The client classifies any 5xx as `unavailable`: it keeps its pending
 * changes, cursor and acks, backs off, and resumes once the variable is
 * removed. Answering before authentication reveals nothing beyond "sync is
 * paused", which is the same for every caller.
 */

import type { Context, MiddlewareHandler } from "hono";
import { newId } from "../db/ids";
import type { AuthedEnv } from "../types";

export function rejectWhileSyncPaused(): MiddlewareHandler<AuthedEnv> {
	return async (c, next) => {
		if (c.env.SYNC_PAUSED !== "true") return next();
		return pausedResponse(c, "paused");
	};
}

/**
 * Limited trial: with `SYNC_ALLOWED_USER_IDS` set, a signed-in user outside
 * the list sees sync as paused. Mounted per sync route *after*
 * `requireSession` (it needs the user) and before the user rate limiter, so
 * a refused request spends no token and writes nothing.
 *
 * Only an unset variable allows everyone. Once it is set, it must be a
 * comma-separated list of user UUIDs; anything else — empty, blank, only
 * commas, an empty entry, or an entry that is not a UUID — refuses everyone,
 * because a mistyped list must not quietly open sync to all users. The id
 * compared is the authenticated user's, from `requireSession`, never one
 * the client sends. Answering 503 rather than 403 matters: the client
 * treats 403 as signed out, but 503 as "try later" and keeps its pending
 * changes.
 */
export function limitSyncToAllowedUsers(): MiddlewareHandler<AuthedEnv> {
	return async (c, next) => {
		const raw = c.env.SYNC_ALLOWED_USER_IDS;
		if (raw === undefined) return next();
		const allowed = parseAllowedUserIds(raw);
		if (allowed?.has(c.get("user").id.toLowerCase())) return next();
		return pausedResponse(c, "not_allowed");
	};
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/** The listed ids, or null when the value is malformed (refuse everyone). */
export function parseAllowedUserIds(raw: string): Set<string> | null {
	const ids = raw.split(",").map((id) => id.trim().toLowerCase());
	if (ids.some((id) => !UUID.test(id))) return null;
	return new Set(ids);
}

function pausedResponse(c: Context<AuthedEnv>, reason: "paused" | "not_allowed") {
	const correlationId = newId();
	// No user id in the log, as elsewhere in sync.
	console.warn(JSON.stringify({ event: "sync_paused", reason, correlationId, method: c.req.method }));
	c.header("Retry-After", "300");
	return c.json(
		{
			error: {
				code: "sync_paused",
				message: "Sync is temporarily paused.",
				correlationId,
			},
		},
		503,
	);
}
