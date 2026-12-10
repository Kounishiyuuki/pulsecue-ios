-- 0007_workout_record_fields
--
-- What the app records about a workout and its sets that 0005 has no place
-- for, so a workout restored on another device is the workout as recorded:
--   * set metadata the app added in schema V16–V19 (#256 RIR, #263 set type
--     and drop parent, #300 superset as recorded; #250 duration is in 0005);
--   * the identity a set needs to be shown and counted at all — its step, its
--     set number, whether it was done, its planned sets and exercise id as
--     recorded, its memo — and the session's routine, day, status and time.
-- Without these a downloaded result could not be grouped, numbered or told
-- from a skipped set.
--
-- Additive only. Every column is nullable with no default, so:
--   * every existing row reads as before — NULL is exactly what an older
--     client meant ("not recorded" / a working set / no drop / no superset);
--   * no row is rewritten, no id changes, no count moves, and the storage
--     triggers from 0006 are untouched;
--   * nothing is backfilled or guessed.
--
-- NULL is meaningful, so the upload path distinguishes a field that is
-- *absent* from the request (keep what is stored — an older client never
-- erases these) from one sent as `null` (clear it). See `stepResultUpsert`.
--
-- Rollback: dropping these columns would destroy data clients have uploaded
-- since. Do not write a down migration that drops them; an older Worker
-- simply ignores the columns, which is the safe way back.

-- Reps in reserve as the app records it: 0, 1, 2, 3, or 4 meaning "4+".
ALTER TABLE step_results ADD COLUMN reps_in_reserve INTEGER
  CHECK (reps_in_reserve IS NULL OR reps_in_reserve BETWEEN 0 AND 4);

-- The app's raw set type ("warmup", "drop", …). NULL is a working set. Kept
-- as sent, so a type a later app adds survives a round trip through this
-- server; only its shape is checked.
ALTER TABLE step_results ADD COLUMN set_type TEXT
  CHECK (set_type IS NULL OR (length(set_type) BETWEEN 1 AND 32));

-- The working set a drop drops from: another step result of the same user
-- and session. No foreign key, on purpose: the parent may arrive in a later
-- upload than the drop, and a parent's tombstone must not rewrite its drops.
-- The upload path refuses a parent that is known to be in another session.
ALTER TABLE step_results ADD COLUMN drop_parent_result_id TEXT
  CHECK (drop_parent_result_id IS NULL OR (length(drop_parent_result_id) BETWEEN 1 AND 64));

-- The superset the set was recorded in and its place there, as recorded —
-- never the routine as it is now.
ALTER TABLE step_results ADD COLUMN superset_group_id TEXT
  CHECK (superset_group_id IS NULL OR (length(superset_group_id) BETWEEN 1 AND 64));
ALTER TABLE step_results ADD COLUMN superset_position INTEGER
  CHECK (superset_position IS NULL OR superset_position BETWEEN 0 AND 999);

-- The set's identity as the app records it.
ALTER TABLE step_results ADD COLUMN step_id TEXT
  CHECK (step_id IS NULL OR (length(step_id) BETWEEN 1 AND 64));
ALTER TABLE step_results ADD COLUMN set_index INTEGER
  CHECK (set_index IS NULL OR set_index BETWEEN 0 AND 10000);
-- 1 done, 0 skipped. NULL only on rows from a client that never sent it.
ALTER TABLE step_results ADD COLUMN done INTEGER
  CHECK (done IS NULL OR done IN (0, 1));
ALTER TABLE step_results ADD COLUMN memo TEXT
  CHECK (memo IS NULL OR length(memo) <= 2000);
ALTER TABLE step_results ADD COLUMN planned_sets_at_execution INTEGER
  CHECK (planned_sets_at_execution IS NULL OR planned_sets_at_execution BETWEEN 0 AND 1000);
ALTER TABLE step_results ADD COLUMN exercise_id_at_execution TEXT
  CHECK (exercise_id_at_execution IS NULL OR (length(exercise_id_at_execution) BETWEEN 1 AND 200));

-- The session's routine (a regular one, or the hidden one a Free Workout
-- runs on), its calendar day, how it ended and its total time. `status` is
-- kept as sent, so a status a later app adds survives a round trip.
ALTER TABLE workout_sessions ADD COLUMN routine_id TEXT
  CHECK (routine_id IS NULL OR (length(routine_id) BETWEEN 1 AND 64));
ALTER TABLE workout_sessions ADD COLUMN day_date INTEGER;
ALTER TABLE workout_sessions ADD COLUMN status TEXT
  CHECK (status IS NULL OR (length(status) BETWEEN 1 AND 32));
ALTER TABLE workout_sessions ADD COLUMN total_seconds INTEGER
  CHECK (total_seconds IS NULL OR total_seconds BETWEEN 0 AND 864000);
