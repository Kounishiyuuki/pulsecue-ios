-- 0008_routine_sync
--
-- Routines for multi-device sync (#306). One row per routine, its steps held
-- in the same row as a JSON array.
--
-- Why one row and not a table of steps: reordering, a superset made or
-- undone, a step added — each is several steps changing together. Stored as
-- separate rows, another device could pull half of such an edit and run a
-- routine that never existed. One row is one revision: a device gets the
-- routine as some device saved it, or not at all.
--
-- Additive only:
--   * a new table; `workout_sessions` and `step_results` are not touched;
--   * no foreign key from any workout row to a routine. A session's
--     `routine_id` and a set's `step_id` stay plain text, so deleting a
--     routine never cascades into, rewrites or orphans workout history;
--   * one new counter column on `user_storage_usage` (default 0, so every
--     existing row is valid as it is).
--
-- Rollback: an older Worker never reads this table. Dropping it would destroy
-- routines clients have uploaded since, so no down migration drops it.

PRAGMA foreign_keys = ON;

CREATE TABLE routines (
  -- Client-generated UUID. Unique per user, not globally.
  id                 TEXT NOT NULL
    CHECK (length(id) BETWEEN 1 AND 64),
  user_id            TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  -- NULL only on a tombstone: a deleted routine keeps no content.
  name               TEXT
    CHECK (name IS NULL OR length(name) BETWEEN 1 AND 200),
  -- "userSaved", "workoutGenerated", "freeWorkout", or what a later app adds;
  -- kept as sent, so a hidden routine stays hidden on every device.
  origin             TEXT
    CHECK (origin IS NULL OR length(origin) BETWEEN 1 AND 32),
  is_pinned          INTEGER
    CHECK (is_pinned IS NULL OR is_pinned IN (0, 1)),
  -- The app's own timestamps (epoch seconds). Shown, never used to decide
  -- which edit wins: that is `change_seq`.
  created_at         INTEGER,
  routine_updated_at INTEGER,
  -- The steps, in order, as the server canonicalised them. Upper bound well
  -- above a 200-step routine; it only stops runaway rows.
  steps_json         TEXT
    CHECK (steps_json IS NULL OR length(steps_json) <= 400000),
  change_seq         INTEGER NOT NULL,
  updated_at         INTEGER NOT NULL,
  deleted_at         INTEGER,
  PRIMARY KEY (user_id, id),
  -- Live rows carry content; tombstones carry none.
  CHECK ((deleted_at IS NULL) = (name IS NOT NULL AND steps_json IS NOT NULL))
);

CREATE INDEX idx_routines_pull
  ON routines (user_id, change_seq);

CREATE TRIGGER trg_routines_require_active_user_insert
BEFORE INSERT ON routines
FOR EACH ROW
WHEN (SELECT state FROM users WHERE id = NEW.user_id) <> 'active'
BEGIN
  SELECT RAISE(ABORT, 'sync_user_not_active');
END;

CREATE TRIGGER trg_routines_require_active_user_update
BEFORE UPDATE ON routines
FOR EACH ROW
WHEN (SELECT state FROM users WHERE id = NEW.user_id) <> 'active'
BEGIN
  SELECT RAISE(ABORT, 'sync_user_not_active');
END;

CREATE TRIGGER trg_routines_tombstone_is_terminal
BEFORE UPDATE ON routines
FOR EACH ROW
WHEN OLD.deleted_at IS NOT NULL AND NEW.deleted_at IS NULL
BEGIN
  SELECT RAISE(ABORT, 'sync_tombstone_is_terminal');
END;

CREATE TRIGGER trg_routines_owner_is_immutable
BEFORE UPDATE OF user_id ON routines
FOR EACH ROW
WHEN OLD.user_id <> NEW.user_id
BEGIN
  SELECT RAISE(ABORT, 'sync_owner_is_immutable');
END;

-- Quota, counted like sessions and step results (0006).
ALTER TABLE user_storage_usage ADD COLUMN routine_count INTEGER NOT NULL DEFAULT 0
  CONSTRAINT storage_quota_routines CHECK (routine_count <= 2000)
  CONSTRAINT storage_usage_routines_nonnegative CHECK (routine_count >= 0);

CREATE TRIGGER trg_routines_count_insert
AFTER INSERT ON routines
FOR EACH ROW
BEGIN
  UPDATE user_storage_usage SET routine_count = routine_count + 1
   WHERE user_id = NEW.user_id;
  SELECT RAISE(ABORT, 'storage_usage_missing')
   WHERE NOT EXISTS (SELECT 1 FROM user_storage_usage WHERE user_id = NEW.user_id);
END;

CREATE TRIGGER trg_routines_count_delete
AFTER DELETE ON routines
FOR EACH ROW
BEGIN
  UPDATE user_storage_usage SET routine_count = routine_count - 1
   WHERE user_id = OLD.user_id;
END;
