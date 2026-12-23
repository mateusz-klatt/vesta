#!/bin/bash
# Self-test for scripts/uat.sh verify_session_revoked using synthetic SQLite DBs.
set -euo pipefail
umask 077

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
uat_script="$repo_root/scripts/uat.sh"

# Use /private/tmp so realpath has no symlinks (macOS /tmp -> /private/tmp).
work="$(mktemp -d /private/tmp/vesta-uat-selftest.XXXXXX)"
cleanup() { rm -rf "$work"; }
trap cleanup EXIT

creds="$work/credentials"
printf 'HESTIA_USER=uat-selftest-user\nHESTIA_PASSWORD=synthetic-password\n' >"$creds"
chmod 600 "$creds"

jti_this="AAECAwQFBgcICQoLDA0ODw"
jti_other="EBESExQVFhcYGRobHB0eHw"
jti_second="ICEiIyQlJicoKSorLC0uLw"
now="$(python3 -I -c 'import time; print(int(time.time()))')"

make_db() {
  local db_path="$1"
  shift
  python3 -I - "$db_path" "$@" <<'PY'
import json, sqlite3, sys
db_path = sys.argv[1]
rows = [json.loads(raw) for raw in sys.argv[2:]]
conn = sqlite3.connect(db_path)
conn.execute("""
CREATE TABLE auth_session_revocations (
    jti VARCHAR NOT NULL,
    username VARCHAR NOT NULL,
    expires_at INTEGER NOT NULL,
    revoked_at FLOAT NOT NULL,
    PRIMARY KEY (jti),
    CONSTRAINT ck_auth_session_revocations_jti CHECK (typeof(jti) = 'text' AND length(jti) = 22 AND instr(jti, char(0)) = 0 AND jti NOT GLOB '*[^A-Za-z0-9_-]*'),
    CONSTRAINT ck_auth_session_revocations_username CHECK (typeof(username) = 'text' AND length(username) > 0 AND instr(username, char(0)) = 0),
    CONSTRAINT ck_auth_session_revocations_expires_at CHECK (typeof(expires_at) = 'integer' AND expires_at > 0),
    CONSTRAINT ck_auth_session_revocations_revoked_at CHECK (typeof(revoked_at) = 'real' AND revoked_at >= 0 AND revoked_at < 9e999)
)
""")
for r in rows:
    conn.execute(
        "INSERT INTO auth_session_revocations (jti, username, expires_at, revoked_at) VALUES (?, ?, ?, ?)",
        (r["jti"], r["username"], r["expires_at"], r["revoked_at"]),
    )
conn.commit()
conn.close()
PY
}

run_check() {
  local case_tmp="$1" db_path="$2" started="${3:-$now}"
  set +e
  output="$(
    (
      # shellcheck source=scripts/uat.sh
      source "$uat_script"
      tmp="$case_tmp"
      snapshot="$creds"
      DEVSTACK_DB="$db_path"
      run_started="$started"
      verify_session_revoked
    ) 2>&1
  )"
  rc=$?
  set -e
}

assert_pass() {
  local name="$1" expected_substr="$2"
  if [[ "$rc" != 0 ]]; then
    echo "FAIL [$name]: expected exit 0, got $rc: $output" >&2
    exit 1
  fi
  if [[ "$output" != *"$expected_substr"* ]]; then
    echo "FAIL [$name]: output missing '$expected_substr': $output" >&2
    exit 1
  fi
}

assert_fail() {
  local name="$1"
  if [[ "$rc" == 0 ]]; then
    echo "FAIL [$name]: expected non-zero exit, got 0: $output" >&2
    exit 1
  fi
  if [[ "$output" != *"cleanup UNCONFIRMED"* ]]; then
    echo "FAIL [$name]: expected 'cleanup UNCONFIRMED', got: $output" >&2
    exit 1
  fi
}

# 1. Grok P2 regression: another session of the same user logged out during the run,
#    but this run's jti is NOT in auth_session_revocations -> MUST FAIL.
case1="$work/case1"
mkdir -p "$case1/tmp"
printf '%s\n' "$jti_this" >"$case1/tmp/session-jtis"
chmod 600 "$case1/tmp/session-jtis"
make_db "$case1/hestia.db" \
  "{\"jti\":\"$jti_other\",\"username\":\"uat-selftest-user\",\"expires_at\":$((now + 3600)),\"revoked_at\":$((now + 1))}"
run_check "$case1/tmp" "$case1/hestia.db"
assert_fail "other_jti_must_not_satisfy"

# 2. This run's jti present, but bound to a different username -> MUST FAIL.
case2="$work/case2"
mkdir -p "$case2/tmp"
printf '%s\n' "$jti_this" >"$case2/tmp/session-jtis"
chmod 600 "$case2/tmp/session-jtis"
make_db "$case2/hestia.db" \
  "{\"jti\":\"$jti_this\",\"username\":\"other-user\",\"expires_at\":$((now + 3600)),\"revoked_at\":$((now + 1))}"
run_check "$case2/tmp" "$case2/hestia.db"
assert_fail "wrong_username_must_fail"

# 3. This run's jti and username present, but revoked_at outside start - 5s window -> MUST FAIL.
case3="$work/case3"
mkdir -p "$case3/tmp"
printf '%s\n' "$jti_this" >"$case3/tmp/session-jtis"
chmod 600 "$case3/tmp/session-jtis"
make_db "$case3/hestia.db" \
  "{\"jti\":\"$jti_this\",\"username\":\"uat-selftest-user\",\"expires_at\":$((now + 3600)),\"revoked_at\":$((now - 10))}"
run_check "$case3/tmp" "$case3/hestia.db"
assert_fail "stale_revoked_at_must_fail"

# 4. This run's jti present alongside another session's jti -> MUST PASS.
case4="$work/case4"
mkdir -p "$case4/tmp"
printf '%s\n' "$jti_this" >"$case4/tmp/session-jtis"
chmod 600 "$case4/tmp/session-jtis"
make_db "$case4/hestia.db" \
  "{\"jti\":\"$jti_other\",\"username\":\"uat-selftest-user\",\"expires_at\":$((now + 3600)),\"revoked_at\":$((now + 1))}" \
  "{\"jti\":\"$jti_this\",\"username\":\"uat-selftest-user\",\"expires_at\":$((now + 3600)),\"revoked_at\":$((now + 2))}"
run_check "$case4/tmp" "$case4/hestia.db"
assert_pass "this_runs_jti_must_pass" "jti-bound session revocation for 1 session(s)"

# 5. Multiple jtis recorded: partial revocation fails, full revocation passes.
case5="$work/case5"
mkdir -p "$case5/tmp"
printf '%s\n%s\n' "$jti_this" "$jti_second" >"$case5/tmp/session-jtis"
chmod 600 "$case5/tmp/session-jtis"
make_db "$case5/partial.db" \
  "{\"jti\":\"$jti_this\",\"username\":\"uat-selftest-user\",\"expires_at\":$((now + 3600)),\"revoked_at\":$((now + 1))}"
run_check "$case5/tmp" "$case5/partial.db"
assert_fail "multi_jti_partial_must_fail"
make_db "$case5/full.db" \
  "{\"jti\":\"$jti_this\",\"username\":\"uat-selftest-user\",\"expires_at\":$((now + 3600)),\"revoked_at\":$((now + 1))}" \
  "{\"jti\":\"$jti_second\",\"username\":\"uat-selftest-user\",\"expires_at\":$((now + 3600)),\"revoked_at\":$((now + 2))}"
run_check "$case5/tmp" "$case5/full.db"
assert_pass "multi_jti_full_must_pass" "jti-bound session revocation for 2 session(s)"

# 6. Fail-closed preconditions: missing/empty/public/symlink/invalid jti record, missing table, missing/symlink DB.
case6="$work/case6"
mkdir -p "$case6/missing" "$case6/empty" "$case6/perm" "$case6/sym" "$case6/notable"
make_db "$case6/good.db" \
  "{\"jti\":\"$jti_this\",\"username\":\"uat-selftest-user\",\"expires_at\":$((now + 3600)),\"revoked_at\":$((now + 1))}"

run_check "$case6/missing" "$case6/good.db"
assert_fail "missing_jti_file_must_fail"

: >"$case6/empty/session-jtis"
chmod 600 "$case6/empty/session-jtis"
run_check "$case6/empty" "$case6/good.db"
assert_fail "empty_jti_file_must_fail"

printf '%s\n' "$jti_this" >"$case6/perm/session-jtis"
chmod 644 "$case6/perm/session-jtis"
run_check "$case6/perm" "$case6/good.db"
assert_fail "non_private_jti_file_must_fail"

printf '%s\n' "$jti_this" >"$case6/sym/target"
chmod 600 "$case6/sym/target"
ln -s "$case6/sym/target" "$case6/sym/session-jtis"
run_check "$case6/sym" "$case6/good.db"
assert_fail "symlink_jti_file_must_fail"

for bad_jti in "short" "v2.payload.mac" "AAAAAAAAAAAAAAAAAAAA' " "${jti_this} "; do
  mkdir -p "$case6/bad"
  printf '%s\n' "$bad_jti" >"$case6/bad/session-jtis"
  chmod 600 "$case6/bad/session-jtis"
  run_check "$case6/bad" "$case6/good.db"
  assert_fail "invalid_jti_must_fail"
  rm -rf "$case6/bad"
done

python3 -I - "$case6/notable.db" <<'PY'
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute("CREATE TABLE unrelated (id INTEGER)")
conn.commit()
conn.close()
PY
run_check "$case4/tmp" "$case6/notable.db"
assert_fail "missing_table_must_fail"

run_check "$case4/tmp" "$case6/does-not-exist.db"
assert_fail "missing_db_must_fail"

ln -s "$case6/good.db" "$case6/link.db"
run_check "$case4/tmp" "$case6/link.db"
assert_fail "symlink_db_must_fail"

# --- verify_alarm_disarmed ---------------------------------------------------
check_alarm() {
  local name="$1" expected="$2" db="$3" expected_err="${4:-}" rc=0 out=""
  # shellcheck source=scripts/uat.sh
  out="$( ( source "$uat_script"; DEVSTACK_DB="$db"; verify_alarm_disarmed ) 2>&1 )" || rc=1
  [[ "$rc" == "$expected" ]] || { echo "FAIL: $name (got $rc, expected $expected): $out" >&2; exit 1; }
  if [[ -n "$expected_err" && "$out" != *"$expected_err"* ]]; then
    echo "FAIL: $name (expected stderr containing '$expected_err', got '$out')" >&2
    exit 1
  fi
}
for mode in armed disarmed auto; do
  python3 -I - "$work/alarm-$mode.db" "$mode" <<'PY'
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute("CREATE TABLE alarm_mode (id INTEGER PRIMARY KEY, mode VARCHAR NOT NULL)")
conn.execute("INSERT INTO alarm_mode VALUES (1, ?)", (sys.argv[2],))
conn.commit()
conn.close()
PY
done
printf 'not a database, only text that sqlite cannot open as one\n' >"$work/alarm-broken.db"
check_alarm armed_must_fail 1 "$work/alarm-armed.db"
check_alarm disarmed_passes 0 "$work/alarm-disarmed.db"
check_alarm auto_passes 0 "$work/alarm-auto.db"
check_alarm no_alarm_table_passes 0 "$case6/notable.db"
check_alarm missing_db_must_fail 1 "$work/alarm-missing.db"
check_alarm broken_db_must_fail 1 "$work/alarm-broken.db"
ln -s "$work/alarm-disarmed.db" "$work/alarm-link.db"
check_alarm symlink_db_must_fail 1 "$work/alarm-link.db" "symlink"
mkdir -p "$work/real-dir"
cp "$work/alarm-disarmed.db" "$work/real-dir/hestia.db"
ln -s "$work/real-dir" "$work/link-dir"
check_alarm parent_symlink_db_must_fail 1 "$work/link-dir/hestia.db" "symlink"

# --- alarm_uat.py symlink refusal --------------------------------------------
alarm_dev="$work/alarm-dev"
mkdir -p "$alarm_dev/data"
: > "$alarm_dev/data/.vesta-devstack"
cp "$work/alarm-disarmed.db" "$work/outside.db"
ln -s "$work/outside.db" "$alarm_dev/data/hestia.db"
alarm_out=""
alarm_rc=0
alarm_out="$(DEVSTACK_HOME="$alarm_dev" HESTIA_DB="$alarm_dev/data/hestia.db" \
  python3 -I "$repo_root/scripts/uat-alarm/alarm_uat.py" summary 2>&1)" || alarm_rc=$?
[[ "$alarm_rc" -ne 0 && "$alarm_out" == *"symlink"* ]] || {
  echo "FAIL: alarm_uat_symlink_db_must_fail (rc=$alarm_rc, out=$alarm_out)" >&2; exit 1
}
ln -s "$work/outside.db" "$alarm_dev/data/.uat-fault"
fault_out=""
fault_rc=0
fault_out="$(DEVSTACK_HOME="$alarm_dev" \
  python3 -I "$repo_root/scripts/uat-alarm/alarm_uat.py" proxy off 2>&1)" || fault_rc=$?
[[ "$fault_rc" -ne 0 && "$fault_out" == *"not a regular file"* ]] || {
  echo "FAIL: alarm_uat_symlink_fault_must_fail (rc=$fault_rc, out=$fault_out)" >&2; exit 1
}

# --- alarm_uat.py watch directory safety -------------------------------------
mkdir -p "$work/watch-real"
chmod 700 "$work/watch-real"
ln -s "$work/watch-real" "$work/watch-link"
watch_out=""
watch_rc=0
watch_out="$(DEVSTACK_HOME="$alarm_dev" \
  python3 -I "$repo_root/scripts/uat-alarm/alarm_uat.py" watch "$work/watch-link" 2>&1)" || watch_rc=$?
[[ "$watch_rc" -ne 0 && "$watch_out" == *"symlink"* ]] || {
  echo "FAIL: alarm_uat_watch_symlink_must_fail (rc=$watch_rc, out=$watch_out)" >&2; exit 1
}
mkdir -p "$work/watch-wide"
chmod 755 "$work/watch-wide"
watch_out=""
watch_rc=0
watch_out="$(DEVSTACK_HOME="$alarm_dev" \
  python3 -I "$repo_root/scripts/uat-alarm/alarm_uat.py" watch "$work/watch-wide" 2>&1)" || watch_rc=$?
[[ "$watch_rc" -ne 0 && "$watch_out" == *"0700"* ]] || {
  echo "FAIL: alarm_uat_watch_mode_must_fail (rc=$watch_rc, out=$watch_out)" >&2; exit 1
}

# --- scripts/uat.sh UAT_ALARM_PLAN / UAT_ALARM_CONTROL_DIR validation --------
dummy_udid="00000000-0000-4000-8000-000000000001"
check_uat_input_fail() {
  local name="$1" expected_err="$2"
  shift 2
  local rc=0 out=""
  out="$(env "$@" bash "$uat_script" 2>&1)" || rc=$?
  [[ "$rc" -ne 0 && "$out" == *"$expected_err"* ]] || {
    echo "FAIL [$name]: expected failure containing '$expected_err', got rc=$rc: $out" >&2; exit 1
  }
}
check_uat_input_fail alarm_plan_invalid "UAT_ALARM_PLAN must be" \
  UAT_DEVICE_UDID="$dummy_udid" UAT_ALARM_PLAN="bogus"
check_uat_input_fail alarm_plan_without_control "UAT_ALARM_PLAN requires UAT_ALARM_CONTROL_DIR" \
  UAT_DEVICE_UDID="$dummy_udid" UAT_ALARM_PLAN="main"
check_uat_input_fail alarm_control_without_plan "UAT_ALARM_CONTROL_DIR requires UAT_ALARM_PLAN" \
  UAT_DEVICE_UDID="$dummy_udid" UAT_ALARM_CONTROL_DIR="$work/watch-real"
check_uat_input_fail alarm_control_symlink "must not contain a symlink" \
  UAT_DEVICE_UDID="$dummy_udid" UAT_ALARM_PLAN="main" UAT_ALARM_CONTROL_DIR="$work/watch-link"
check_uat_input_fail alarm_control_bad_mode "must have mode 0700" \
  UAT_DEVICE_UDID="$dummy_udid" UAT_ALARM_PLAN="main" UAT_ALARM_CONTROL_DIR="$work/watch-wide"

echo "PASS: all verify_session_revoked, verify_alarm_disarmed, alarm_uat, and alarm-plan input self-tests passed"
