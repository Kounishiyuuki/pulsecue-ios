#!/usr/bin/env bash
# Makes a fresh, local-only D1 for the iOS sync integration tests
# (Pulse CueTests/WorkoutSyncLocalWorkerTests.swift) and writes the test
# sessions' tokens to an env file. Never touches a remote database: every
# wrangler call is --local with its own --persist-to directory.
#
# Each scenario gets its own two accounts (two devices of one account, plus
# another account), so the per-user upload rate limit never carries from one
# scenario to the next.
#
#   server/scripts/local-sync-it-accounts.sh <persist-dir> <tokens.env>
#   npx wrangler dev --config wrangler.api.jsonc --local --persist-to <persist-dir> --port 8787 \
#     --var SYNC_ACCESS:everyone   # sync refuses everyone without an explicit mode
#   set -a; . <tokens.env>; set +a   # then run the suite with TEST_RUNNER_ vars
#
# The paused-server scenarios also need a second Worker on the same D1 with
# sync paused, and its URL as TEST_RUNNER_WORKOUT_SYNC_LOCAL_PAUSED_URL:
#   npx wrangler dev --config wrangler.api.jsonc --local --persist-to <persist-dir> \
#     --port 8788 --inspector-port 9330 --var SYNC_ACCESS:everyone --var SYNC_PAUSED:true
#
# The recovery scenarios (WorkoutSyncLocalRecoveryTests) also take
# TEST_RUNNER_WORKOUT_SYNC_LOCAL_DOWN_URL, a loopback port nothing listens on,
# and, for the restart check, TEST_RUNNER_WORKOUT_SYNC_RESTART_PHASE=write|read
# with TEST_RUNNER_WORKOUT_SYNC_RESTART_SESSION_ID: run `write`, stop and
# restart the Worker on the same --persist-to, then run `read`. After the
# deletion scenario, the deleted user (u-d-1) must have no row left in any
# table that belongs to a user, while the other account (u-d-2) keeps its:
#   npx wrangler d1 execute pulsecue-api --local --config wrangler.api.jsonc \
#     --persist-to <persist-dir> --json --command "$(cat <<'SQL'
#   SELECT u, (SELECT COUNT(*) FROM users WHERE id=u) + (SELECT COUNT(*) FROM sessions WHERE user_id=u)
#     + (SELECT COUNT(*) FROM user_change_seq WHERE user_id=u) + (SELECT COUNT(*) FROM workout_sessions WHERE user_id=u)
#     + (SELECT COUNT(*) FROM step_results WHERE user_id=u) + (SELECT COUNT(*) FROM routines WHERE user_id=u)
#     + (SELECT COUNT(*) FROM user_storage_usage WHERE user_id=u) AS rows
#   FROM (SELECT 'u-d-1' AS u UNION ALL SELECT 'u-d-2');
#   SQL
#   )"
#
# The tokens are written only to <tokens.env>, never printed.
set -euo pipefail
persist=${1:?persist dir}
out=${2:?tokens env file}
cd "$(dirname "$0")/.."
rm -rf "$persist"
mkdir -p "$persist"
npx wrangler d1 migrations apply pulsecue-api --local --config wrangler.api.jsonc --persist-to "$persist" >/dev/null

hash() { printf %s "$1" | shasum -a 256 | cut -d' ' -f1; }
now=$(date +%s)
exp=$((now + 86400 * 30))
sql=""
: > "$out"
chmod 600 "$out"
# scenario prefix : env prefix
for spec in "w:WORKOUT_SYNC_TOKEN" "r:WORKOUT_SYNC_ROUTINE_TOKEN" "m:WORKOUT_SYNC_METADATA_TOKEN" "g:WORKOUT_SYNC_REVIEW_TOKEN" "p:WORKOUT_SYNC_PAUSE_TOKEN" "x:WORKOUT_SYNC_RECOVERY_TOKEN" "b:WORKOUT_SYNC_RESTORE_TOKEN" "q:WORKOUT_SYNC_OLD_BACKUP_TOKEN" "d:WORKOUT_SYNC_DELETE_TOKEN"; do
	p=${spec%%:*}
	env=${spec#*:}
	a=$(openssl rand -hex 24); b=$(openssl rand -hex 24); o=$(openssl rand -hex 24)
	sql+="INSERT INTO users (id,state,created_at,updated_at) VALUES ('u-$p-1','active',$now,$now),('u-$p-2','active',$now,$now);"
	sql+="INSERT INTO user_change_seq (user_id,seq) VALUES ('u-$p-1',0),('u-$p-2',0);"
	sql+="INSERT INTO sessions (id,user_id,token_sha256,created_at,last_used_at,expires_at,device_name) VALUES"
	sql+=" ('s-$p-a','u-$p-1','$(hash "$a")',$now,$now,$exp,'A'),('s-$p-b','u-$p-1','$(hash "$b")',$now,$now,$exp,'B'),('s-$p-o','u-$p-2','$(hash "$o")',$now,$now,$exp,'O');"
	printf 'TEST_RUNNER_%s_A=%s\nTEST_RUNNER_%s_B=%s\nTEST_RUNNER_%s_OTHER=%s\n' "$env" "$a" "$env" "$b" "$env" "$o" >> "$out"
done
npx wrangler d1 execute pulsecue-api --local --config wrangler.api.jsonc --persist-to "$persist" --command "$sql" >/dev/null
echo "local D1 ready at $persist; tokens written to $out"
