#!/bin/bash
# Holds what scripts/gate-lib.sh promises, on a gate of five steps in a repository of the run's own: two test steps
# failing in one run are both named and the steps between and after them ran; a failing check ends the run there;
# a run asked for checks alone runs no test; and only a pass is recorded, by the tree.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
GATE_LIB="$here/gate-lib.sh"
work=$(mktemp -d -t notes-gate-lib-test.XXXXXX)
trap 'rm -rf "$work"' EXIT
export GATE_RECORD="$work/passes.tsv"

fail() {
    echo "gate-lib-test: $1" >&2
    exit 1
}

mkdir "$work/repo"
cd "$work/repo"
git init -q
git config user.email gate@test
git config user.name gate
echo a > file
git add file
git commit -qm init

export GATE_LIB work
cat > gate.sh <<'GATE'
#!/bin/bash
set -euo pipefail
GATE_NAME=${GATE_NAME:-probe}
source "$GATE_LIB"
trap gate_finish EXIT
[ "${CHECK_FAILS:-}" != 1 ] || gate_check "a check" false
if [ "${CHECKS_ONLY:-}" = 1 ]; then gate_checks_done; fi
gate_test "first" bash -c '[ "${FIRST_FAILS:-}" = 1 ] && exit 1; exit 0'
touch "$work/second-ran"
gate_test "second" true
gate_test "third" bash -c 'echo "third says why"; [ "${THIRD_FAILS:-}" != 1 ]'
touch "$work/fourth-ran"
gate_test "fourth" true
GATE
chmod +x gate.sh

# 1. Two test steps fail in one run: both are named, the others ran, the failure's own words were printed.
rm -f "$work/second-ran" "$work/fourth-ran"
out=$(FIRST_FAILS=1 THIRD_FAILS=1 ./gate.sh 2>&1) && fail "a run with two failing test steps passed"
status=$?
[ "$status" -eq 1 ] || fail "a run with two failing test steps ended with status $status"
[ -e "$work/second-ran" ] && [ -e "$work/fourth-ran" ] || fail "a failing test step kept a later test step from running"
grep -q "^third says why" <<<"$out" || fail "a failing test step's own words were not printed: $out"
last=$(tail -1 <<<"$out")
[ "$last" = "probe gate: FAILED: first, third" ] || fail "the last line names not exactly the failed steps: $last"
[ ! -e "$GATE_RECORD" ] || fail "a failing run was recorded"

# 2. A failing check ends the run there.
rm -f "$work/second-ran" "$work/fourth-ran"
out=$(CHECK_FAILS=1 ./gate.sh 2>&1) && fail "a run with a failing check passed"
[ ! -e "$work/second-ran" ] || fail "a test step ran past a failing check"
[ "$(tail -1 <<<"$out")" = 'probe gate: FAILED at the check "a check", which ends the gate at once' ] ||
    fail "the last line does not name the failed check: $out"
[ ! -e "$GATE_RECORD" ] || fail "a run stopped at a check was recorded"

# 3. A run asked for its checks alone runs no test and records nothing.
rm -f "$work/second-ran" "$work/fourth-ran"
out=$(CHECKS_ONLY=1 ./gate.sh 2>&1) || fail "a checks-only run failed: $out"
[ ! -e "$work/second-ran" ] || fail "a checks-only run ran a test step"
[ "$(tail -1 <<<"$out")" = "checks: OK (the test steps are the gate's to run)" ] || fail "a checks-only run's last line: $out"
[ ! -e "$GATE_RECORD" ] || fail "a checks-only run was recorded"

# 4. A pass is recorded once, by the tree of the working copy. An edit makes another tree, committed or not, that
# the pass does not cover; the record keeps the first.
out=$(./gate.sh 2>&1) || fail "a passing run failed: $out"
[ "$(tail -1 <<<"$out")" = "probe gate: OK" ] || fail "a passing run's last line: $out"
[ "$(wc -l < "$GATE_RECORD" | tr -d ' ')" = 1 ] || fail "a passing run is not exactly one record line"
tree=$(source "$GATE_LIB"; gate_tree)
( source "$GATE_LIB"; gate_recorded probe ) || fail "the tree a passing run recorded is not recorded"
echo b >> file
edited=$(source "$GATE_LIB"; gate_tree)
[ "$edited" != "$tree" ] || fail "an edit left the tree as it was"
( source "$GATE_LIB"; gate_recorded probe ) && fail "an edited working copy is recorded as passed"
git commit -qam edit
[ "$(source "$GATE_LIB"; gate_tree)" = "$edited" ] || fail "committing the same content changed its tree"
( source "$GATE_LIB"; gate_recorded probe ) && fail "a committed change is recorded as passed"
( source "$GATE_LIB"; gate_recorded probe "$tree" ) || fail "the record lost the earlier pass"

# 5. scripts/gate.sh runs both gates for what is ready: a test failure in one leaves the other running and both
# are named; a failing check in the first ends the run before the second starts.
cat > fake-gate.sh <<'FAKE'
#!/bin/bash
echo "fake gate $1 ran with status ${FAKE_STATUS:-0}"
exit "${FAKE_STATUS:-0}"
FAKE
chmod +x fake-gate.sh
run_suite() {
    SERVER_GATE="$PWD/fake-gate.sh" APP_GATE="$PWD/fake-gate.sh" "$here/gate.sh" "$@"
}
out=$(FAKE_STATUS=1 run_suite 2>&1) && fail "the suite passed with a gate failing its tests"
[ "$(tail -1 <<<"$out")" = "gate: FAILED: in the server app gate, its steps named above" ] || fail "two failing gates: $out"
[ "$(grep -c "fake gate .* ran" <<<"$out")" = 2 ] || fail "a gate did not run after the other's test failure: $out"
out=$(FAKE_STATUS=3 run_suite 2>&1) && fail "the suite passed with a gate failing a check"
[ "$(tail -1 <<<"$out")" = "gate: FAILED at a check, named above, which ends the gate at once" ] || fail "a failing check: $out"
[ "$(grep -c "fake gate .* ran" <<<"$out")" = 1 ] || fail "the second gate ran past the first's failing check: $out"
out=$(run_suite 2>&1) || fail "the suite failed with both gates passing: $out"
[ "$(tail -1 <<<"$out")" = "gate: OK" ] || fail "a passing suite's last line: $out"

echo "gate-lib-test: OK"
