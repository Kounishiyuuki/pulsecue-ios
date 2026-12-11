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

import type { MiddlewareHandler } from "hono";
import { newId } from "../db/ids";
import type { AuthedEnv } from "../types";

export function rejectWhileSyncPaused(): MiddlewareHandler<AuthedEnv> {
	return async (c, next) => {
		if (c.env.SYNC_PAUSED !== "true") return next();
		const correlationId = newId();
		console.warn(JSON.stringify({ event: "sync_paused", correlationId, method: c.req.method }));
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
	};
}
