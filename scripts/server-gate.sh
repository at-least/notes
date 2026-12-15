#!/bin/bash
# The server's gate. Its checks end the run where one fails; then its test step runs to its end, and the run's
# last line names it if it failed (scripts/gate-lib.sh). `--checks` runs the checks alone, and builds on lab too.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/gate-lib.sh
GATE_NAME=server
trap gate_finish EXIT

case "${1:-}" in
    "") ;;
    --checks) GATE_CHECKS_ONLY=1 ;;
    *) echo "usage: scripts/server-gate.sh [--checks]" >&2; exit 2 ;;
esac

rule_checks() {
    # Support.swift, the harness, makes the store the server serves; a test's own file goes in through HTTP alone.
    if grep -rnE --exclude=Support.swift '@testable|Store\(path:|store\.(putNote|deleteNote|putKeyring|keyring|changes)\(|SQLiteDatabase\(|import OneDB' server/Tests/AcceptanceTests/; then
        echo "a test in AcceptanceTests reaches past the server's HTTP entry point" >&2
        return 1
    fi

    # Each test's files are in a folder that goes when the test ends, however it ends
    if grep -rnE --include='*.swift' --exclude=TemporaryFolder.swift 'emporaryDirectory|itemReplacementDirectory|mkdtemp|mkstemp' server/Tests; then
        echo "a test makes a temporary file that nothing removes: use withTemporaryFolder (server/Tests/ServerTestSupport/TemporaryFolder.swift)" >&2
        return 1
    fi

    # Support.swift's store is closed by the server it is given to
    if grep -rnE --include='*.swift' --exclude=TemporaryFolder.swift --exclude=Support.swift '(^|[^A-Za-z])Store(\.init)?\((path:|$)|\.init\(path:' server/Tests; then
        echo "a test opens a store that nothing closes: use withStore(at:) (server/Tests/ServerTestSupport/TemporaryFolder.swift)" >&2
        return 1
    fi

    # swift build takes one --product: given two on a line it builds the last alone (seen on lab, 2026-12-13: the
    # rehearsal binary was built, the deployed one was not)
    if grep -rnE 'swift build[^|;&]*--product[^|;&]*--product' scripts server/Tests app/NotesCore/Tests; then
        echo "a swift build names two products: only the last is built; one build per product" >&2
        return 1
    fi

    if grep -rnIE --exclude-dir=.build '[(]user 20|[(]user$|[(]audit 20' server scripts PLAN.md AGENTS.md README.md; then
        echo "a dated record of a decision stands where a test should hold it" >&2
        return 1
    fi

    # The test step, which an edit to this script could take out with it: the gate would then pass while holding
    # nothing of it.
    if ! grep -q '^gate_test "swift test (server)"' "$0"; then
        echo "the server gate lost its test step \"swift test (server)\"" >&2
        return 1
    fi
}

gate_check "the gate's own test" scripts/gate-lib-test.sh
gate_check "swift-format lint" scripts/swift-format.sh lint
gate_check "swift build (server)" bash -c 'cd server && swift build'
gate_check "the rule checks" rule_checks

if [ "${GATE_CHECKS_ONLY:-}" = 1 ]; then gate_checks_done; fi

gate_test "swift test (server)" bash -c 'cd server && swift test'
