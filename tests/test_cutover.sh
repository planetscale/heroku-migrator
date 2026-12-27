#!/usr/bin/env bash
set -euo pipefail
# =============================================================================
# test_cutover.sh -- cutover readiness and recovery endpoints.
#
# Starts the status server against a fake bucardo binary and a temp state dir,
# then drives every readiness scenario over HTTP. Needs no database.
#
# Usage: bash tests/test_cutover.sh
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TEST_PORT="${TEST_PORT:-9876}"
TEST_STATE_DIR="$(mktemp -d)"
FAKE_BIN_DIR="$(mktemp -d)"
FAKE_BUCARDO_OUTPUT="$TEST_STATE_DIR/bucardo_output.txt"

PASS=0
FAIL=0
SERVER_PID=""

cleanup() {
  if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$TEST_STATE_DIR" "$FAKE_BIN_DIR"
}
trap cleanup EXIT

# --- Helpers ----------------------------------------------------------------

log()  { printf "\033[1;34m[TEST]\033[0m %s\n" "$*"; }
pass() { PASS=$((PASS + 1)); printf "\033[1;32m  PASS\033[0m %s\n" "$*"; }
fail() { FAIL=$((FAIL + 1)); printf "\033[1;31m  FAIL\033[0m %s\n" "$*"; }

write_status() {
  cat > "$TEST_STATE_DIR/status.json"
}

write_bucardo_output() {
  cat > "$FAKE_BUCARDO_OUTPUT"
}

# $1=method $2=path $3=expected_http_code $4=optional body grep pattern
http_check() {
  local method="$1" path="$2" expect_code="$3" expect_body="${4:-}"
  local url="http://127.0.0.1:$TEST_PORT$path"
  local response code body
  response=$(curl -s -w "\n%{http_code}" -H "Content-Length: 0" -X "$method" "$url" 2>/dev/null)
  code=$(echo "$response" | tail -1)
  body=$(echo "$response" | sed '$d')

  if [ "$code" != "$expect_code" ]; then
    fail "$method $path → HTTP $code (expected $expect_code)"
    printf "    response: %s\n" "$body"
    return 1
  fi

  if [ -n "$expect_body" ]; then
    if echo "$body" | grep -q "$expect_body"; then
      pass "$method $path → HTTP $code, body contains '$expect_body'"
    else
      fail "$method $path → HTTP $code but body missing '$expect_body'"
      printf "    response: %s\n" "$body"
      return 1
    fi
  else
    pass "$method $path → HTTP $code"
  fi
  return 0
}

# Extract a JSON field (shallow, for simple checks)
json_field() {
  local body="$1" field="$2"
  echo "$body" | ruby -rjson -e "puts JSON.parse(STDIN.read).dig(*ARGV.map{|a| a =~ /\A\d+\z/ ? a.to_i : a})" "$field" 2>/dev/null
}

get_status_field() {
  local field="$1"
  local body
  body=$(curl -s "http://127.0.0.1:$TEST_PORT/status" 2>/dev/null)
  echo "$body" | ruby -rjson -e '
    data = JSON.parse(STDIN.read)
    keys = ARGV[0].split(".")
    val = keys.reduce(data) { |d, k| d.is_a?(Hash) ? d[k] : nil }
    puts val.to_s
  ' "$field" 2>/dev/null
}

now_iso() {
  ruby -e "puts Time.now.utc.strftime('%b %d, %Y %H:%M:%S')"
}

# --- Create fake bucardo binary --------------------------------------------

cat > "$FAKE_BIN_DIR/bucardo" << 'FAKE_BUCARDO'
#!/bin/sh
if [ -f "$FAKE_BUCARDO_OUTPUT" ]; then
  cat "$FAKE_BUCARDO_OUTPUT"
else
  echo ""
fi
FAKE_BUCARDO
chmod +x "$FAKE_BIN_DIR/bucardo"

# Simulate failures independently for catalog, privilege and size queries.
cat > "$FAKE_BIN_DIR/psql" << 'FAKE_PSQL'
#!/bin/sh
case "$*" in
  *"DO \$cutover"*)
    [ -f "$TEST_STATE_DIR/privileges_ok" ] || exit 1 ;;
  *"count(*) FROM _ps_migrator.dropped_indexes"*) cat "$TEST_STATE_DIR/missing_indexes" 2>/dev/null || echo 0 ;;
  *"i.indisprimary"*) [ ! -f "$TEST_STATE_DIR/key_failure" ] || exit 2 ;;
  *"pg_total_relation_size"*)
    if [ -n "$1" ]; then printf 'users|1000\norders|1000\n'; else printf 'users|0\norders|0\n'; fi ;;
esac
exit 0
FAKE_PSQL
chmod +x "$FAKE_BIN_DIR/psql"

# --- Start the server -------------------------------------------------------

log "Starting test server on port $TEST_PORT..."

export TZ=UTC
export TEST_STATE_DIR
export FAKE_BUCARDO_OUTPUT
export PORT="$TEST_PORT"
export PASSWORD="test"
export DISABLE_AUTH="true"
export DISABLE_NOTIFICATIONS="true"
export HEROKU_URL="postgres://fakeuser:fakepass@localhost:5432/fakedb"
export PLANETSCALE_URL=""
export PATH="$FAKE_BIN_DIR:$PATH"

ruby "$SCRIPT_DIR/test_server_wrapper.rb" &
SERVER_PID=$!

# Wait for server to be ready
for i in $(seq 1 30); do
  if curl -s "http://127.0.0.1:$TEST_PORT/health" >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done

if ! curl -s "http://127.0.0.1:$TEST_PORT/health" >/dev/null 2>&1; then
  echo "ERROR: Server failed to start"
  exit 1
fi

log "Server running (PID $SERVER_PID)"
echo ""

# === SCENARIO 1: Cutover blocked (initial copy not finished) ================

log "Scenario 1: Cutover blocked - initial copy not finished"

write_status << 'EOF'
{"phase":"replicating","state":"running","message":"Replicating","error":null,"started_at":"2026-01-01T00:00:00Z"}
EOF

RECENT_TIME=$(now_iso)
write_bucardo_output << EOF
======================================================================
Sync name                : planetscale_import
Current state            : Good
Source relgroup/database : planetscale_import / heroku
Tables in sync           : 10
Status                   : Active
Onetimecopy              : Yes
Last good                : $RECENT_TIME (time to run: 2s)
Last error:              :
======================================================================
EOF

http_check POST /switch-traffic 409 "cutover_blocked"

# === SCENARIO 2: Cutover warning (replication_not_healthy) ==================

log "Scenario 2: Cutover warning - stale error, no recent good sync"

write_status << 'EOF'
{"phase":"replicating","state":"running","message":"Replicating","error":null,"started_at":"2026-01-01T00:00:00Z"}
EOF

write_bucardo_output << 'EOF'
======================================================================
Sync name                : planetscale_import
Current state            : Good
Source relgroup/database : planetscale_import / heroku
Tables in sync           : 10
Status                   : Active
Onetimecopy              : No
Last good                : Jan 01, 2025 00:00:00 (time to run: 2s)
Last error:              : Ended (CTL 999)
======================================================================
EOF

http_check POST /switch-traffic 409 "cutover_override_required"

# === SCENARIO 3: Cutover warning with force override ========================

log "Scenario 3: Cutover warning with force override"

# Status and bucardo output same as scenario 2 (already set)

# force=1 should pass the readiness gate. The REVOKE will fail (fake psql)
# but we verify it doesn't return cutover_blocked or cutover_override_required.
response=$(curl -s -w "\n%{http_code}" -X POST -H "Content-Length: 0" -H "Content-Type: text/plain" "http://127.0.0.1:$TEST_PORT/switch-traffic?force=1" 2>/dev/null)
code=$(echo "$response" | tail -1)
body=$(echo "$response" | sed '$d')

if echo "$body" | grep -q "cutover_blocked\|cutover_override_required"; then
  fail "POST /switch-traffic?force=1 still blocked by readiness"
  printf "    response: %s\n" "$body"
else
  pass "POST /switch-traffic?force=1 → HTTP $code, passed readiness gate"
fi

# Reset status back to replicating for next scenario
write_status << 'EOF'
{"phase":"replicating","state":"running","message":"Replicating","error":null,"started_at":"2026-01-01T00:00:00Z"}
EOF

http_check POST '/switch-traffic?force=1&reviewed=%5B%5D' 409 'Cutover warnings changed'
http_check POST '/switch-traffic?force=1&reviewed=%5B%22replication_not_healthy%22%5D' 200 '"success":false'
http_check POST /cleanup 409
http_check POST /revert-switch 409

# === SCENARIO 4: Cutover ready (no errors) ==================================

log "Scenario 4: Cutover ready - clean state"

RECENT_TIME=$(now_iso)
write_bucardo_output << EOF
======================================================================
Sync name                : planetscale_import
Current state            : Good
Source relgroup/database : planetscale_import / heroku
Tables in sync           : 10
Status                   : Active
Onetimecopy              : No
Last good                : $RECENT_TIME (time to run: 2s)
Last error:              :
======================================================================
EOF

level=$(get_status_field "cutover_readiness.level")
if [ "$level" = "ready" ]; then
  pass "GET /status → cutover_readiness.level=ready"
else
  fail "GET /status → cutover_readiness.level=$level (expected ready)"
fi

http_check POST /switch-traffic 200 '"success":false'
[ "$(get_status_field phase)" = replicating ] && pass "Failed REVOKE keeps replication active" || fail "Failed REVOKE advanced phase"
http_check POST /pause-sync 200 '"success":true'
[ "$(get_status_field cutover_readiness.level)" = blocked ] && pass "Paused replication blocks readiness" || fail "Paused replication reported ready"
http_check POST '/switch-traffic?force=1' 409 "replication_paused"
http_check POST /switch-traffic 409 "Resume replication"
http_check POST /resume-sync 200 '"success":true'
[ "$(get_status_field cutover_readiness.level)" = ready ] && pass "Resuming restores readiness" || fail "Resume left stale blocker"
touch "$TEST_STATE_DIR/privileges_ok"
http_check POST /switch-traffic 200 '"success":true'
http_check POST /pause-sync 409
http_check POST /abort 409
rm -f "$TEST_STATE_DIR/privileges_ok"
http_check POST /revert-switch 200 '"success":false'
[ "$(get_status_field phase)" = switched ] && pass "Failed GRANT stays switched" || fail "Failed GRANT changed phase"
touch "$TEST_STATE_DIR/privileges_ok"
http_check POST /revert-switch 200 '"success":true'
http_check POST /cleanup 409
[ ! -f "$TEST_STATE_DIR/rm_bucardo_repl_called" ] && pass "Stale cleanup never started teardown" || fail "Cleanup ran after revert"

# === SCENARIO 5: Stale error with recent good sync ==========================

log "Scenario 5: Stale error with recent good sync → should be ready"

RECENT_TIME=$(now_iso)
write_bucardo_output << EOF
======================================================================
Sync name                : planetscale_import
Current state            : Good
Source relgroup/database : planetscale_import / heroku
Tables in sync           : 10
Status                   : Active
Onetimecopy              : No
Last good                : $RECENT_TIME (time to run: 2s)
Last error:              : Ended (CTL 14640)
======================================================================
EOF

level=$(get_status_field "cutover_readiness.level")
if [ "$level" = "ready" ]; then
  pass "GET /status → cutover_readiness.level=ready (stale error ignored)"
else
  fail "GET /status → cutover_readiness.level=$level (expected ready, stale error should be ignored)"
fi

# === SCENARIO 6: Unknown current_state with recent good sync ================

log "Scenario 6: Unknown current_state with recent good sync → should be ready"

RECENT_TIME=$(now_iso)
write_bucardo_output << EOF
======================================================================
Sync name                : planetscale_import
Current state            : Syncing
Source relgroup/database : planetscale_import / heroku
Tables in sync           : 10
Status                   : Active
Onetimecopy              : No
Last good                : $RECENT_TIME (time to run: 2s)
Last error:              :
======================================================================
EOF

level=$(get_status_field "cutover_readiness.level")
if [ "$level" = "ready" ]; then
  pass "GET /status → cutover_readiness.level=ready (unknown state overridden by recent sync)"
else
  fail "GET /status → cutover_readiness.level=$level (expected ready)"
fi

# === SCENARIO 7: Abort from error, then start a new migration ==============

log "Scenario 7: Abort from error, then Start a New Migration"

write_status << 'EOF'
{"phase":"error","state":"setup_failed","message":"Setup failed","error":"something broke","started_at":"2026-01-01T00:00:00Z"}
EOF
rm -f "$TEST_STATE_DIR/rm_bucardo_repl_called"

http_check POST /abort 200 '"success":true'

phase=""
for _ in $(seq 1 20); do
  phase=$(get_status_field "phase")
  [ "$phase" = "aborted" ] && break
  sleep 0.5
done
if [ "$phase" = "aborted" ]; then
  pass "After abort from error, phase=aborted"
else
  fail "After abort from error, phase=$phase (expected aborted)"
fi

if [ -f "$TEST_STATE_DIR/rm_bucardo_repl_called" ]; then
  pass "Abort ran rm-bucardo-repl.sh to remove Bucardo from the source"
else
  fail "Abort did not run rm-bucardo-repl.sh"
fi

http_check POST /reset 200 '"success":true'
phase=$(get_status_field "phase")
if [ "$phase" = "waiting" ]; then
  pass "After Start a New Migration, phase=waiting"
else
  fail "After Start a New Migration, phase=$phase (expected waiting)"
fi

# === SCENARIO 8: Start a New Migration blocked mid-run ======================

log "Scenario 8: Start a New Migration blocked from a running phase"

write_status << 'EOF'
{"phase":"replicating","state":"running","message":"Replicating","error":null,"started_at":"2026-01-01T00:00:00Z"}
EOF

http_check POST /reset 409

# === SCENARIO 9: Setup failure fails closed =================================
#
# add-track-indexes.sh runs inside mk-bucardo-repl.sh under `set -e`, so if it
# cannot index the source's Bucardo track tables the whole setup exits non-zero.
# This asserts the migration then lands in a visible error state instead of
# advancing to ready_to_copy -- the fail-closed guarantee the wiring relies on.

log "Scenario 9: Replication setup failure fails closed"

write_status << 'EOF'
{"phase":"waiting","state":"ready","message":"Ready to start migration.","error":null}
EOF
rm -f "$TEST_STATE_DIR/mk_bucardo_repl_called" "$TEST_STATE_DIR/call_log"
echo 1 > "$TEST_STATE_DIR/mk_bucardo_repl_exit"

http_check POST /start-migration 200 '"success":true'

phase=""
for _ in $(seq 1 40); do
  phase=$(get_status_field "phase")
  [ "$phase" = "error" ] && break
  sleep 0.5
done

if [ "$phase" = "error" ]; then
  pass "Setup failure -> phase=error (never reaches ready_to_copy)"
else
  fail "Setup failure -> phase=$phase (expected error)"
fi

state=$(get_status_field "state")
if [ "$state" = "setup_failed" ]; then
  pass "Setup failure -> state=setup_failed"
else
  fail "Setup failure -> state=$state (expected setup_failed)"
fi

if get_status_field "error" | grep -q "FAKE_SETUP_FAILURE"; then
  pass "Setup script stderr surfaced in the error field"
else
  fail "Setup script stderr missing from error field: $(get_status_field "error")"
fi

if [ -f "$TEST_STATE_DIR/mk_bucardo_repl_called" ]; then
  pass "mk-bucardo-repl.sh ran (failure came from setup, not earlier)"
else
  fail "mk-bucardo-repl.sh never ran"
fi

echo 0 > "$TEST_STATE_DIR/mk_bucardo_repl_exit"

log "Catalog lookup failures must block both preflight and start"
write_status << 'EOF'
{"phase":"waiting","state":"ready"}
EOF
rm -f "$TEST_STATE_DIR/mk_bucardo_repl_called"
touch "$TEST_STATE_DIR/key_failure"
http_check GET /preflight-checks 503 '"all_tables_valid":false'
http_check POST /start-migration 503 '"success":false'
[ ! -f "$TEST_STATE_DIR/mk_bucardo_repl_called" ] && pass "Preflight failure blocked setup" || fail "Setup ran without preflight"
rm -f "$TEST_STATE_DIR/key_failure"
http_check GET /preflight-checks 200 '"all_tables_valid":true'

log "Enrolled tables are not proof of copy progress"
write_status << 'EOF'
{"phase":"copying","state":"initial_copy"}
EOF
write_bucardo_output << 'EOF'
Current state : Copy orders
Tables in sync : 2
Onetimecopy : Yes
EOF
rm -f "$TEST_STATE_DIR/copy_progress.json"
http_check GET /status 200 '"tables_completed":0,"total_tables":2'
http_check GET /status 200 '"copied_bytes":0,"total_bytes":2000'

log "Cutover remembers incomplete indexes even after teardown"
write_status << 'EOF'
{"phase":"replicating","state":"running"}
EOF
write_bucardo_output << 'EOF'
Current state : Good
Onetimecopy : No
EOF
echo 1 > "$TEST_STATE_DIR/missing_indexes"
http_check POST /switch-traffic 409 "cutover_override_required"
http_check POST '/switch-traffic?force=1&reviewed=%5B%22deferred_indexes_not_rebuilt%20%281%29%22%5D' 200 '"success":true'
http_check GET /status 200 '"unbuilt_indexes":1'
http_check POST /cleanup 200 '"success":true'
for _ in $(seq 1 20); do
  [ "$(get_status_field phase)" = completed ] && break
  sleep 0.1
done
http_check GET /status 200 '"phase":"completed"'
http_check GET /status 200 '"unbuilt_indexes":1'
http_check POST /cleanup 409

# === Summary ================================================================

echo ""
echo "========================================"
printf "Results: \033[1;32m%d passed\033[0m, \033[1;31m%d failed\033[0m\n" "$PASS" "$FAIL"
echo "========================================"

if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
