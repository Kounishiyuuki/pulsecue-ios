-- 0007_step_result_set_metadata
--
-- What a set *was*, beyond its load: the fields the app records locally since
-- schema V16–V19 and that sync has had no place for (#256, #263, #300).
-- `duration_seconds` (#250) already exists since 0005.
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
