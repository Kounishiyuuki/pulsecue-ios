/**
 * Routine sync: one row per routine, its steps inside it (migration 0008).
 *
 * Every write is conditional (`baseChangeSeq` is required, never optional):
 * the same rules as workout records (`planConditional`), with no
 * unconditional path for an older client to fall back on — there is none.
 *
 * A routine is one revision. Its steps are replaced together, so a reorder or
 * a superset change reaches another device whole or not at all.
 */
import type { EpochSeconds, SqlDatabase, SqlStatement } from "../types";
import { nowSeconds } from "./ids";
import {
	type AcceptedRecord,
	type ConflictRecord,
	SyncDuplicateIdError,
	SyncPayloadTooLargeError,
	activeUserChangeSeq,
	assertAccountActive,
	chunkIds,
	planConditional,
	readPage,
	readSequenceFromBatch,
	splitOutcome,
	translateWriteAbort,
} from "./workoutSync";

/** Server-side shape version of a routine record. */
export const ROUTINE_SYNC_VERSION = 1;
export const MAX_ROUTINES_PER_REQUEST = 100;
export const MAX_STEPS_PER_ROUTINE = 200;

export interface RoutineStepInput {
	id: string;
	order: number;
	title: string;
	sets: number;
	repsTarget: number;
	restSeconds: number;
	note: string;
	isWarmup: boolean;
	exerciseId: string | null;
	supersetGroupId: string | null;
	updatedAt: number | null;
}

export interface RoutineInput {
	id: string;
	/** Required: `null` creates only if absent; a number writes only at that revision. */
	baseChangeSeq: number | null;
	deleted?: boolean;
	name?: string;
	origin?: string;
	isPinned?: boolean;
	createdAt?: number;
	updatedAt?: number;
	steps?: RoutineStepInput[];
}

export interface RoutineRow {
	id: string;
	user_id: string;
	name: string | null;
	origin: string | null;
	is_pinned: number | null;
	created_at: number | null;
	routine_updated_at: number | null;
	steps_json: string | null;
	change_seq: number;
	updated_at: number;
	deleted_at: number | null;
}

export interface RoutineUploadResult {
	changeSeq: number;
	accepted: AcceptedRecord[];
	conflicts: ConflictRecord<RoutineRow>[];
}

/** Fixed key order, so equal steps are an equal string. */
export function canonicalSteps(steps: RoutineStepInput[]): string {
	return JSON.stringify(
		steps.map((s) => ({
			id: s.id,
			order: s.order,
			title: s.title,
			sets: s.sets,
			repsTarget: s.repsTarget,
			restSeconds: s.restSeconds,
			note: s.note,
			isWarmup: s.isWarmup,
			exerciseId: s.exerciseId,
			supersetGroupId: s.supersetGroupId,
			updatedAt: s.updatedAt,
		})),
	);
}

function routineMatches(input: RoutineInput, stored: RoutineRow): boolean {
	if (input.deleted || stored.deleted_at !== null) {
		return Boolean(input.deleted) && stored.deleted_at !== null;
	}
	return (
		input.name === stored.name &&
		input.origin === stored.origin &&
		(input.isPinned ? 1 : 0) === stored.is_pinned &&
		input.createdAt === stored.created_at &&
		input.updatedAt === stored.routine_updated_at &&
		canonicalSteps(input.steps ?? []) === stored.steps_json
	);
}

function assertWellFormed(routines: RoutineInput[]): void {
	if (routines.length > MAX_ROUTINES_PER_REQUEST) throw new SyncPayloadTooLargeError();
	if (new Set(routines.map((r) => r.id)).size !== routines.length) throw new SyncDuplicateIdError();
	// A step belongs to one routine. The same step id twice in one upload is
	// a client bug that would make two routines fight over a step.
	const stepIds = routines.flatMap((r) => (r.deleted ? [] : (r.steps ?? []).map((s) => s.id)));
	if (new Set(stepIds).size !== stepIds.length) throw new SyncDuplicateIdError();
}

async function storedRoutines(db: SqlDatabase, userId: string, ids: string[]): Promise<Map<string, RoutineRow>> {
	const found = new Map<string, RoutineRow>();
	for (const chunk of chunkIds(ids)) {
		const { results } = await db
			.prepare(`SELECT * FROM routines WHERE user_id = ? AND id IN (${chunk.map(() => "?").join(", ")})`)
			.bind(userId, ...chunk)
			.all<RoutineRow>();
		for (const row of results) found.set(row.id, row);
	}
	return found;
}

const NEXT_SEQ = `(SELECT seq FROM user_change_seq WHERE user_id = ?)`;

function routineUpsert(db: SqlDatabase, userId: string, r: RoutineInput, now: EpochSeconds): SqlStatement {
	const live = !r.deleted;
	// `null` base: never update an existing row (create only if absent).
	const guard = r.baseChangeSeq === null ? " WHERE 0" : " WHERE routines.change_seq = ?";
	const sql = `INSERT INTO routines
		(id, user_id, name, origin, is_pinned, created_at, routine_updated_at, steps_json, change_seq, updated_at, deleted_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ${NEXT_SEQ}, ?, ?)
		ON CONFLICT (user_id, id) DO UPDATE SET
		  name = excluded.name,
		  origin = excluded.origin,
		  is_pinned = excluded.is_pinned,
		  created_at = excluded.created_at,
		  routine_updated_at = excluded.routine_updated_at,
		  steps_json = excluded.steps_json,
		  change_seq = excluded.change_seq,
		  updated_at = excluded.updated_at,
		  deleted_at = excluded.deleted_at${guard}`;
	const binds: unknown[] = [
		r.id,
		userId,
		live ? r.name : null,
		live ? r.origin : null,
		live ? (r.isPinned ? 1 : 0) : null,
		live ? r.createdAt : null,
		live ? r.updatedAt : null,
		live ? canonicalSteps(r.steps ?? []) : null,
		userId,
		now,
		live ? null : now,
	];
	if (r.baseChangeSeq !== null) binds.push(r.baseChangeSeq);
	return db.prepare(sql).bind(...binds);
}

export async function uploadRoutines(
	db: SqlDatabase,
	userId: string,
	routines: RoutineInput[],
	now: EpochSeconds = nowSeconds(),
): Promise<RoutineUploadResult> {
	assertWellFormed(routines);
	if (routines.length === 0) {
		return { changeSeq: await activeUserChangeSeq(db, userId), accepted: [], conflicts: [] };
	}

	const plan = planConditional(
		routines,
		await storedRoutines(db, userId, routines.map((r) => r.id)),
		routineMatches,
	);
	if (plan.write.length === 0) {
		return { changeSeq: await activeUserChangeSeq(db, userId), accepted: plan.unchanged, conflicts: plan.conflicts };
	}

	const statements: SqlStatement[] = [
		db.prepare(`UPDATE user_change_seq SET seq = seq + 1 WHERE user_id = ?`).bind(userId),
		...plan.write.map((r) => routineUpsert(db, userId, r, now)),
		db.prepare(`SELECT seq FROM user_change_seq WHERE user_id = ?`).bind(userId),
	];
	let batchResults: { results: unknown[] }[];
	try {
		batchResults = (await db.batch<{ seq: number }>(statements)) as unknown as { results: unknown[] }[];
	} catch (error) {
		throw translateWriteAbort(error);
	}
	const changeSeq = readSequenceFromBatch(batchResults);
	const changed = (index: number) =>
		Number((batchResults[1 + index] as { meta?: { changes?: number } }).meta?.changes ?? 1) > 0;
	const outcome = splitOutcome(plan.write, changed, changeSeq);
	const raced = await storedRoutines(db, userId, outcome.raced.map((r) => r.id));
	return {
		changeSeq,
		accepted: [...plan.unchanged, ...outcome.accepted],
		conflicts: [...plan.conflicts, ...outcome.raced.map((r) => ({ id: r.id, server: raced.get(r.id) ?? null }))],
	};
}

/** Same paging and cursor rules as workouts (`readPage`). */
export async function pullRoutines(
	db: SqlDatabase,
	userId: string,
	sinceSeq: number,
	limit = MAX_ROUTINES_PER_REQUEST,
): Promise<{ routines: RoutineRow[]; changeSeq: number; hasMore: boolean }> {
	const snapshotSeq = await activeUserChangeSeq(db, userId);
	const page = await readPage<RoutineRow>(db, "routines", userId, sinceSeq, limit, snapshotSeq);
	await assertAccountActive(db, userId);
	return { routines: page.rows, changeSeq: page.cursor, hasMore: page.cursor < snapshotSeq };
}
