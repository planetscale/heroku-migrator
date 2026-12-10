#!/usr/bin/env bash
set -uo pipefail
# =============================================================================
# test_copy_status.sh -- initial-copy completion detection after a restart.
#
# Regression test for the container-recreate bug: a recreated container
# re-initdbs the Bucardo control DB, so the `planetscale_import` sync is gone
# and `bucardo status planetscale_import` prints nothing. That used to be read
# as "copy finished", so the entrypoint resumed with --no-initial-copy and the
# status server promoted the run to `replicating` with seed rows missing.
#
# Covers, against a fake `bucardo` on PATH (no Docker, no database):
#   1. entrypoint.sh resume decision (resume_copy_decision/compute_resume_plan)
#   2. server.rb get_bucardo_status -> initial_copy_phase
#   3. a live status server: the run holds in `copying` while copy state is
#      unknown and only transitions on an explicit Onetimecopy: No
#
# Usage: bash tests/test_copy_status.sh
# =============================================================================

export TZ=UTC
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TEST_PORT="${TEST_PORT:-9877}"
WORK_DIR="$(mktemp -d)"
TEST_STATE_DIR="$WORK_DIR/state"
FAKE_BIN_DIR="$WORK_DIR/bin"
FIXTURES="$WORK_DIR/fixtures"
mkdir -p "$TEST_STATE_DIR" "$FAKE_BIN_DIR" "$FIXTURES"

PASS=0
FAIL=0
SERVER_PID=""

cleanup() {
  if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

log()  { printf "\033[1;34m[TEST]\033[0m %s\n" "$*"; }
pass() { PASS=$((PASS + 1)); printf "\033[1;32m  PASS\033[0m %s\n" "$*"; }
fail() { FAIL=$((FAIL + 1)); printf "\033[1;31m  FAIL\033[0m %s\n" "$*"; }

expect_eq() {  # $1=label $2=actual $3=expected
  if [ "$2" = "$3" ]; then pass "$1 = '$3'"; else fail "$1 = '$2' (expected '$3')"; fi
}

now_iso() { ruby -e "puts Time.now.utc.strftime('%b %d, %Y %H:%M:%S')"; }

# --- Fake bucardo -------------------------------------------------------------
# Prints $FAKE_BUCARDO_OUTPUT (if it exists); exits $FAKE_BUCARDO_EXIT (default 0)
# with a stderr message, like `bucardo status <missing sync>`.
cat > "$FAKE_BIN_DIR/bucardo" <<'FAKE_BUCARDO'
#!/bin/sh
code="${FAKE_BUCARDO_EXIT:-0}"
if [ -n "${FAKE_BUCARDO_EXIT_FILE:-}" ] && [ -f "$FAKE_BUCARDO_EXIT_FILE" ]; then
  code=$(cat "$FAKE_BUCARDO_EXIT_FILE")
fi
if [ "$code" != "0" ]; then
  echo "No syncs found matching: $*" >&2
  exit "$code"
fi
[ -f "${FAKE_BUCARDO_OUTPUT:-}" ] && cat "$FAKE_BUCARDO_OUTPUT"
exit 0
FAKE_BUCARDO
chmod +x "$FAKE_BIN_DIR/bucardo"

# The status server's state writes go through ps_migrate_query, which
# test_server_wrapper.rb stubs; it appends each query here.
PS_MIGRATE_SQL_LOG="$WORK_DIR/ps_migrate_sql.log"
: > "$PS_MIGRATE_SQL_LOG"
export PS_MIGRATE_SQL_LOG
cat > "$FAKE_BIN_DIR/psql" <<'FAKE_PSQL'
#!/bin/sh
echo "fake psql: $*" >&2
exit 1
FAKE_PSQL
chmod +x "$FAKE_BIN_DIR/psql"

export PATH="$FAKE_BIN_DIR:$PATH"

# --- Fixtures -------------------------------------------------------------------
RECENT_TIME=$(now_iso)

: > "$FIXTURES/empty.txt"

write_sync_fixture() {  # $1=file $2=Onetimecopy line ("" to omit)
  {
    echo "======================================================================"
    echo "Sync name                : planetscale_import"
    echo "Current state            : Good"
    echo "Source relgroup/database : planetscale_import / heroku"
    echo "Tables in sync           : 10"
    echo "Status                   : Active"
    [ -n "$2" ] && echo "$2"
    echo "Last good                : $RECENT_TIME (time to run: 2s)"
    echo "Last error:              :"
    echo "======================================================================"
  } > "$1"
}
write_sync_fixture "$FIXTURES/yes.txt"    "Onetimecopy              : Yes"
write_sync_fixture "$FIXTURES/no.txt"     "Onetimecopy              : No"
# Healthy sync with no Onetimecopy line: the old server fallback called this
# "finished" because current_state was real.
write_sync_fixture "$FIXTURES/noline.txt" ""
write_sync_fixture "$FIXTURES/odd.txt"    "Onetimecopy              : ???"

# =============================================================================
# 1. entrypoint.sh resume decision
# =============================================================================
log "entrypoint.sh: resume decision"

# Extract the two functions by name (definition line through the first
# column-0 closing brace), so the test does not depend on comment markers.
PLAN_LIB="$WORK_DIR/resume-plan.sh"
awk '
  /^(resume_copy_decision|compute_resume_plan)\(\) *\{/ { grab = 1 }
  grab { print }
  grab && /^\}/ { grab = 0 }
' "$PROJECT_DIR/entrypoint.sh" > "$PLAN_LIB"
if grep -q '^compute_resume_plan()' "$PLAN_LIB" && grep -q '^resume_copy_decision()' "$PLAN_LIB"; then
  pass "extracted resume_copy_decision/compute_resume_plan from entrypoint.sh"
else
  fail "could not extract resume_copy_decision/compute_resume_plan from entrypoint.sh"
fi

if grep -q 'SELECT copy_completed_at FROM _ps_migrator.migration_state' "$PROJECT_DIR/entrypoint.sh"; then
  pass "entrypoint reads migration_state.copy_completed_at"
else
  fail "entrypoint never reads migration_state.copy_completed_at"
fi

if bash -n "$PROJECT_DIR/entrypoint.sh"; then
  pass "entrypoint.sh parses (bash -n)"
else
  fail "entrypoint.sh has a syntax error"
fi

if grep -q 'compute_resume_plan "\$PERSISTED_PHASE"' "$PROJECT_DIR/entrypoint.sh"; then
  pass "entrypoint resume path calls compute_resume_plan"
else
  fail "entrypoint resume path does not call compute_resume_plan"
fi
if grep -q 'RESUMED_STATE="copy_status_unknown"' "$PROJECT_DIR/entrypoint.sh"; then
  pass "entrypoint lands an unknown copy in state copy_status_unknown"
else
  fail "entrypoint never writes state copy_status_unknown"
fi
if grep -q '"state":"resuming_replication"' "$PROJECT_DIR/entrypoint.sh"; then
  pass "entrypoint marks a resume without copy as state resuming_replication"
else
  fail "entrypoint never writes state resuming_replication"
fi

# Runs compute_resume_plan in a subshell (set -e, like entrypoint.sh) and
# prints "<decision>|<RESUME_ARGS>|<should_skip>|<COPY_STATUS_UNKNOWN>".
run_plan() {  # $1=persisted phase $2=fixture file $3=bucardo exit code $4=copy_completed_at ("" = unset)
  FAKE_BUCARDO_OUTPUT="$2" FAKE_BUCARDO_EXIT="$3" bash -c '
    set -e
    . "$1"
    PERSISTED_COPY_COMPLETED="$3"
    d=$(resume_copy_decision)
    compute_resume_plan "$2" >/dev/null
    echo "$d|$RESUME_ARGS|$should_skip_initial_copy|$COPY_STATUS_UNKNOWN"
  ' _ "$PLAN_LIB" "$1" "${4:-}"
}

check_plan() {  # $1=label $2=phase $3=fixture $4=exit $5=decision $6=skip(0/1) $7=unknown(0/1) [$8=copy_completed_at]
  local out decision args skip unknown
  out=$(run_plan "$2" "$3" "$4" "${8:-}")
  IFS='|' read -r decision args skip unknown <<<"$out"
  if [ "$2" = "copying" ]; then
    expect_eq "$1: resume_copy_decision" "$decision" "$5"
  fi
  expect_eq "$1: should_skip_initial_copy" "$skip" "$6"
  expect_eq "$1: COPY_STATUS_UNKNOWN" "$unknown" "$7"
  if [ "$6" = "1" ]; then
    case "$args" in *--no-initial-copy*) pass "$1: RESUME_ARGS has --no-initial-copy";;
      *) fail "$1: RESUME_ARGS='$args' lacks --no-initial-copy";; esac
  else
    case "$args" in *--no-initial-copy*) fail "$1: RESUME_ARGS='$args' must NOT have --no-initial-copy";;
      *) pass "$1: RESUME_ARGS='$args' (full initial copy)";; esac
  fi
}

check_plan "copying, empty status output"     copying "$FIXTURES/empty.txt"  0 unknown     0 1
check_plan "copying, sync missing (exit 1)"   copying "$FIXTURES/empty.txt"  1 unknown     0 1
check_plan "copying, no Onetimecopy line"     copying "$FIXTURES/noline.txt" 0 unknown     0 1
check_plan "copying, unrecognised value"      copying "$FIXTURES/odd.txt"    0 unknown     0 1
check_plan "copying, Onetimecopy: Yes"        copying "$FIXTURES/yes.txt"    0 in_progress 0 0
check_plan "copying, Onetimecopy: No"         copying "$FIXTURES/no.txt"     0 complete    1 0
check_plan "replicating (no status needed)"   replicating "$FIXTURES/empty.txt" 0 -        1 0

# Restart during delta sync while the persisted phase still says `copying`
# (the server had seen Onetimecopy: No and recorded copy_completed_at, but had
# not yet promoted the phase). The recreated container lost the sync, so
# Bucardo cannot say; the marker must resume in delta mode, not re-copy.
DONE_AT="2026-01-01T01:00:00Z"
check_plan "delta sync, sync missing, copy recorded complete"  copying "$FIXTURES/empty.txt"  1 unknown     1 0 "$DONE_AT"
check_plan "delta sync, empty output, copy recorded complete"  copying "$FIXTURES/empty.txt"  0 unknown     1 0 "$DONE_AT"
check_plan "delta sync, no Onetimecopy line, recorded complete" copying "$FIXTURES/noline.txt" 0 unknown    1 0 "$DONE_AT"
# A live sync that says Yes wins over the marker: trust Bucardo.
check_plan "Onetimecopy: Yes overrides recorded completion"    copying "$FIXTURES/yes.txt"    0 in_progress 0 0 "$DONE_AT"
check_plan "replicating, sync missing"                         replicating "$FIXTURES/empty.txt" 1 -        1 0

# =============================================================================
# 2. server.rb get_bucardo_status -> initial_copy_phase
# =============================================================================
log "server.rb: get_bucardo_status"

parse_phase() {  # $1=fixture $2=bucardo exit code -> initial_copy_phase or "nil"
  FAKE_BUCARDO_OUTPUT="$1" FAKE_BUCARDO_EXIT="$2" ruby -rjson -e '
    src = File.read(ARGV[0])
    fn = src[/^def get_bucardo_status\b.*?^end\n/m] or abort("get_bucardo_status not found")
    eval(fn)
    s = get_bucardo_status
    puts(s.nil? ? "nil" : (s["initial_copy_phase"] || "missing"))
  ' "$PROJECT_DIR/status-server/server.rb"
}

expect_eq "empty output -> get_bucardo_status"            "$(parse_phase "$FIXTURES/empty.txt" 0)"  "nil"
expect_eq "sync missing (exit 1) -> get_bucardo_status"   "$(parse_phase "$FIXTURES/empty.txt" 1)"  "nil"
expect_eq "no Onetimecopy line -> initial_copy_phase"     "$(parse_phase "$FIXTURES/noline.txt" 0)" "unknown"
expect_eq "unrecognised Onetimecopy -> initial_copy_phase" "$(parse_phase "$FIXTURES/odd.txt" 0)"   "unknown"
expect_eq "Onetimecopy: Yes -> initial_copy_phase"        "$(parse_phase "$FIXTURES/yes.txt" 0)"    "in-progress"
expect_eq "Onetimecopy: No -> initial_copy_phase"         "$(parse_phase "$FIXTURES/no.txt" 0)"     "finished"

# copy_completed_at bookkeeping, with ps_migrate_query stubbed to record SQL.
log "server.rb: copy_completed_at marker"
MARKER_OUT=$(ruby -rjson -rtime -e '
  src = File.read(ARGV[0])
  PLANETSCALE_URL = "postgres://fake"
  MIGRATION_STATE_TABLE = "_ps_migrator.migration_state"
  $sql = []
  def ps_migrate_query(sql); $sql << sql; system("true"); ""; end
  %w[ensure_migration_state_table mark_copy_completed write_persistent_state].each do |name|
    fn = src[/^def #{name}\b.*?^end\n/m] or abort("#{name} not found")
    eval(fn)
  end
  src[/^\$copy_completed_marked = false$/] or abort("$copy_completed_marked init not found")
  $copy_completed_marked = false
  update = ->(s) { s.include?("SET copy_completed_at = \x27") }
  res = {}
  $sql.clear; mark_copy_completed
  res["first_mark_updates"]  = $sql.count(&update)
  res["guarded_is_null"]     = $sql.any? { |s| update.(s) && s.include?("copy_completed_at IS NULL") }
  $sql.clear; mark_copy_completed
  res["second_mark_updates"] = $sql.count(&update)
  $sql.clear; write_persistent_state("replicating", started_at: "x")
  res["replicating_clears"]  = $sql.any? { |s| s.include?("copy_completed_at = NULL") }
  $sql.clear; write_persistent_state("starting", started_at: "x")
  res["starting_clears"]     = $sql.any? { |s| s.include?("copy_completed_at = NULL") }
  $sql.clear; mark_copy_completed
  res["mark_after_new_run"]  = $sql.count(&update)
  $sql.clear; write_persistent_state("waiting")
  res["waiting_clears"]      = $sql.any? { |s| s.include?("copy_completed_at = NULL") }
  $sql.clear; ensure_migration_state_table
  res["adds_column"]         = $sql.any? { |s| s.include?("ADD COLUMN IF NOT EXISTS copy_completed_at") }
  puts JSON.generate(res)
' "$PROJECT_DIR/status-server/server.rb" 2>&1)
marker_field() { printf '%s' "$MARKER_OUT" | ruby -rjson -e 'puts JSON.parse(STDIN.read)[ARGV[0]].to_s rescue puts "parse-error"' "$1"; }
expect_eq "mark_copy_completed issues one UPDATE"              "$(marker_field first_mark_updates)"  "1"
expect_eq "UPDATE only fills an unset marker (IS NULL guard)"   "$(marker_field guarded_is_null)"     "true"
expect_eq "second mark is a no-op (memoised)"                   "$(marker_field second_mark_updates)" "0"
expect_eq "write_persistent_state(replicating) keeps marker"    "$(marker_field replicating_clears)"  "false"
expect_eq "write_persistent_state(starting) clears marker"      "$(marker_field starting_clears)"     "true"
expect_eq "new run re-arms mark_copy_completed"                 "$(marker_field mark_after_new_run)"  "1"
expect_eq "write_persistent_state(waiting) clears marker"       "$(marker_field waiting_clears)"      "true"
expect_eq "state table gains copy_completed_at on old installs" "$(marker_field adds_column)"         "true"

# =============================================================================
# 3. Live status server: hold in copying until an explicit "No"
# =============================================================================
log "status server: phase holds while copy status is unknown"

FAKE_BUCARDO_OUTPUT="$TEST_STATE_DIR/bucardo_output.txt"
FAKE_BUCARDO_EXIT_FILE="$TEST_STATE_DIR/bucardo_exit"
echo 0 > "$FAKE_BUCARDO_EXIT_FILE"
: > "$FAKE_BUCARDO_OUTPUT"

# Exactly what the entrypoint writes after resuming with a lost sync.
cat > "$TEST_STATE_DIR/status.json" <<'EOF'
{"phase":"copying","state":"copy_status_unknown","message":"Previous copy progress was lost on restart; restarting initial copy.","error":null,"started_at":"2026-01-01T00:00:00Z"}
EOF

export TEST_STATE_DIR FAKE_BUCARDO_OUTPUT FAKE_BUCARDO_EXIT_FILE
export PORT="$TEST_PORT" PASSWORD="test" DISABLE_AUTH="true" DISABLE_NOTIFICATIONS="true"
export HEROKU_URL="postgres://fakeuser:fakepass@localhost:5432/fakedb"
export PLANETSCALE_URL=""
unset FAKE_BUCARDO_EXIT

ruby "$SCRIPT_DIR/test_server_wrapper.rb" >"$WORK_DIR/server.log" 2>&1 &
SERVER_PID=$!

for _ in $(seq 1 30); do
  curl -s "http://127.0.0.1:$TEST_PORT/health" >/dev/null 2>&1 && break
  sleep 0.5
done
if ! curl -s "http://127.0.0.1:$TEST_PORT/health" >/dev/null 2>&1; then
  fail "status server failed to start"
  cat "$WORK_DIR/server.log"
  exit 1
fi

# Fetch /status once; print the requested dotted fields, '|'-separated.
status_fields() {
  curl -s "http://127.0.0.1:$TEST_PORT/status" | ruby -rjson -e '
    d = JSON.parse(STDIN.read)
    puts ARGV.map { |k| v = k.split(".").reduce(d) { |h, p| h.is_a?(Hash) ? h[p] : nil }; v.nil? ? "nil" : v.to_s }.join("|")
  ' "$@"
}
file_phase() { ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["phase"]' "$TEST_STATE_DIR/status.json"; }

checklist_copy_complete() {
  curl -s "http://127.0.0.1:$TEST_PORT/status" | ruby -rjson -e '
    d = JSON.parse(STDIN.read)
    steps = d.dig("progress_signals", "event_checklist", "steps") || []
    s = steps.find { |x| x["id"] == "initial_copy_complete" }
    puts(s ? s["status"] : "absent")
  '
}

# Poll /status several times over ~2s; the phase must never leave copying.
hold_check() {  # $1=label $2=expected state $3=expected initial_copy_phase
  local i out phase state copy moved=0
  for i in 1 2 3 4 5; do
    out=$(status_fields phase state bucardo.initial_copy_phase)
    IFS='|' read -r phase state copy <<<"$out"
    [ "$phase" = "copying" ] || moved=1
    sleep 0.4
  done
  if [ "$moved" -eq 0 ]; then pass "$1: phase stayed copying across 5 polls"; else fail "$1: phase moved to '$phase'"; fi
  expect_eq "$1: state" "$state" "$2"
  expect_eq "$1: bucardo.initial_copy_phase" "$copy" "$3"
  expect_eq "$1: status.json phase" "$(file_phase)" "copying"
  local cc; cc=$(checklist_copy_complete)
  if [ "$cc" = "complete" ]; then
    fail "$1: checklist claims 'Initial copy complete'"
  else
    pass "$1: checklist does not claim 'Initial copy complete' ($cc)"
  fi
}

# Sync missing, bucardo prints nothing -> status unavailable, no transition.
cp "$FIXTURES/empty.txt" "$FAKE_BUCARDO_OUTPUT"
hold_check "empty bucardo output" "copy_status_unknown" "nil"

# Sync missing, bucardo exits non-zero.
echo 1 > "$FAKE_BUCARDO_EXIT_FILE"
hold_check "bucardo status exits 1" "copy_status_unknown" "nil"
echo 0 > "$FAKE_BUCARDO_EXIT_FILE"

# Healthy-looking sync with no Onetimecopy line: previously "finished" ->
# promoted to replicating. Must now route to copy_status_ambiguous.
cp "$FIXTURES/noline.txt" "$FAKE_BUCARDO_OUTPUT"
hold_check "no Onetimecopy line" "copy_status_ambiguous" "unknown"

# Recreated sync running the redone copy: entrypoint's state is preserved.
cp "$FIXTURES/yes.txt" "$FAKE_BUCARDO_OUTPUT"
hold_check "Onetimecopy: Yes" "copy_status_unknown" "in-progress"

# Nothing above was an explicit No, so the copy must not have been recorded
# complete (that would let a later restart skip a copy that never finished).
if grep -q "SET copy_completed_at = '" "$PS_MIGRATE_SQL_LOG"; then
  fail "copy_completed_at written before an explicit Onetimecopy: No"
else
  pass "copy_completed_at not written while copy was unknown / in progress"
fi

# Explicit No after the copy really ran -> leaves copying.
cp "$FIXTURES/no.txt" "$FAKE_BUCARDO_OUTPUT"
out=$(status_fields phase state bucardo.initial_copy_phase)
if grep -q "SET copy_completed_at = '" "$PS_MIGRATE_SQL_LOG"; then
  pass "Onetimecopy: No recorded copy_completed_at on the target"
else
  fail "Onetimecopy: No did not record copy_completed_at"
fi
IFS='|' read -r phase state copy <<<"$out"
expect_eq "Onetimecopy: No: bucardo.initial_copy_phase" "$copy" "finished"
case "$phase" in
  replicating|rebuilding_indexes) pass "Onetimecopy: No: transitioned copying -> $phase" ;;
  *) fail "Onetimecopy: No: phase=$phase (expected replicating or rebuilding_indexes)" ;;
esac

# =============================================================================
echo ""
echo "========================================"
printf "Results: \033[1;32m%d passed\033[0m, \033[1;31m%d failed\033[0m\n" "$PASS" "$FAIL"
echo "========================================"
[ "$FAIL" -eq 0 ]
