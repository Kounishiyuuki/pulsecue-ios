/**
 * `POST /v1/sync/routines` and `GET /v1/sync/routines`.
 *
 * A routine and its steps are one record with one revision (`changeSeq`).
 * Every record must carry `baseChangeSeq`; there is no unconditional write.
 * Response shape mirrors `/v1/sync/workouts`: `accepted` / `conflicts` per
 * record, a conflict is not an error (200), and the stored row comes back
 * with it so the client can decide without a pull.
 */
import type { Context } from "hono";
import { z } from "zod";
import {
	MAX_ROUTINES_PER_REQUEST,
	MAX_STEPS_PER_ROUTINE,
	ROUTINE_SYNC_VERSION,
	type RoutineRow,
	pullRoutines,
	uploadRoutines,
} from "../db/routineSync";
import { newId } from "../db/ids";
import {
	REVISION_VERSION,
	SyncAccountNotActiveError,
	SyncCorruptSequenceError,
	SyncDuplicateIdError,
	SyncPayloadTooLargeError,
	SyncStorageQuotaExceededError,
} from "../db/workoutSync";
import type { AuthedEnv } from "../types";
import { accountGone, invariantViolation, quotaExceeded, readJson, reject } from "./syncWorkouts";

const uuidLike = z.string().min(1).max(64);
const epoch = z.number().int().min(0).max(4_102_444_800);

const stepSchema = z
	.object({
		id: uuidLike,
		order: z.number().int().min(0).max(10_000),
		title: z.string().min(1).max(200),
		sets: z.number().int().min(1).max(100),
		repsTarget: z.number().int().min(0).max(10_000),
		restSeconds: z.number().int().min(0).max(86_400),
		note: z.string().max(2000),
		isWarmup: z.boolean(),
		exerciseId: z.string().min(1).max(200).nullable(),
		supersetGroupId: uuidLike.nullable(),
		updatedAt: epoch.nullable(),
	})
	.strict();

const routineSchema = z.union([
	z
		.object({
			id: uuidLike,
			baseChangeSeq: z.number().int().min(0).nullable(),
			deleted: z.literal(true),
		})
		.strict(),
	z
		.object({
			id: uuidLike,
			baseChangeSeq: z.number().int().min(0).nullable(),
			deleted: z.literal(false).optional(),
			name: z.string().min(1).max(200),
			origin: z.string().regex(/^[A-Za-z][A-Za-z0-9_]{0,31}$/),
			isPinned: z.boolean(),
			createdAt: epoch,
			updatedAt: epoch,
			steps: z.array(stepSchema).max(MAX_STEPS_PER_ROUTINE),
		})
		.strict(),
]);

const uploadSchema = z.object({ routines: z.array(routineSchema).max(MAX_ROUTINES_PER_REQUEST) }).strict();

export function routineDTO(row: RoutineRow) {
	const deleted = row.deleted_at !== null;
	return {
		id: row.id,
		changeSeq: row.change_seq,
		deleted,
		name: row.name,
		origin: row.origin,
		isPinned: row.is_pinned === null ? null : row.is_pinned === 1,
		createdAt: row.created_at,
		updatedAt: row.routine_updated_at,
		steps: row.steps_json === null ? null : (JSON.parse(row.steps_json) as unknown[]),
	};
}

export function makeUploadRoutinesHandler(deps: { now?: () => number } = {}) {
	return async (c: Context<AuthedEnv>) => {
		const user = c.get("user");
		const now = deps.now?.() ?? Math.floor(Date.now() / 1000);
		const correlationId = newId();
		const parsed = uploadSchema.safeParse(await readJson(c));
		if (!parsed.success) return reject(c, correlationId, "malformed_request", 400);
		try {
			const result = await uploadRoutines(c.env.DB, user.id, parsed.data.routines, now);
			return c.json({
				changeSeq: result.changeSeq,
				routineSyncVersion: ROUTINE_SYNC_VERSION,
				revisionVersion: REVISION_VERSION,
				accepted: result.accepted,
				conflicts: result.conflicts.map(({ id, server }) => ({
					id,
					server: server === null ? null : routineDTO(server),
				})),
			});
		} catch (error) {
			if (error instanceof SyncPayloadTooLargeError) return reject(c, correlationId, "too_many_records", 400);
			if (error instanceof SyncDuplicateIdError) return reject(c, correlationId, "duplicate_id", 400);
			if (error instanceof SyncStorageQuotaExceededError) return quotaExceeded(c, correlationId, error.resource);
			if (error instanceof SyncAccountNotActiveError) return accountGone(c, correlationId);
			throw error;
		}
	};
}

export async function handlePullRoutines(c: Context<AuthedEnv>) {
	const user = c.get("user");
	const since = Number(c.req.query("since") ?? "0");
	if (!Number.isInteger(since) || since < 0) return reject(c, newId(), "malformed_request", 400);
	let data: Awaited<ReturnType<typeof pullRoutines>>;
	try {
		data = await pullRoutines(c.env.DB, user.id, since);
	} catch (error) {
		if (error instanceof SyncAccountNotActiveError) return accountGone(c, newId());
		if (error instanceof SyncCorruptSequenceError) return invariantViolation(c, newId());
		throw error;
	}
	return c.json({
		changeSeq: data.changeSeq,
		hasMore: data.hasMore,
		routineSyncVersion: ROUTINE_SYNC_VERSION,
		revisionVersion: REVISION_VERSION,
		routines: data.routines.map(routineDTO),
	});
}
