#!/bin/bash
# This repo's gate: the whole suite, once, for every change ready. The server's gate, then the app's.
#   scripts/gate.sh           both, each to its end: a failing test step is named, the other test steps run, and
#                             the last line names every gate that failed; a failing check ends the run at once
#   scripts/gate.sh --checks  the checks of both, for a builder beside others: the test steps are the gate's to run
#   scripts/gate.sh passed    whether the working copy's tree already passed both; it records nothing
set -uo pipefail
cd "$(dirname "$0")/.."
# The two gates, as commands a test can replace with gates of its own.
SERVER_GATE=${SERVER_GATE:-scripts/server-gate.sh}
APP_GATE=${APP_GATE:-scripts/app-gate.sh}

case "${1:-}" in
    --checks) "$SERVER_GATE" --checks && "$APP_GATE" --checks ;;
    passed)
        source scripts/gate-lib.sh
        tree=$(gate_tree)
        for gate in server app; do
            if ! gate_recorded "$gate" "$tree"; then
                echo "no: the $gate gate has no pass recorded for this tree"
                exit 1
            fi
        done
        echo "yes: the server gate and the app gate passed on this tree"
        ;;
    "")
        failed=()
        stopped=0
        "$SERVER_GATE" || {
            status=$?
            if [ "$status" -eq 3 ]; then stopped=1; else failed+=(server); fi
        }
        if [ "$stopped" -eq 0 ]; then
            "$APP_GATE" || {
                status=$?
                if [ "$status" -eq 3 ]; then stopped=1; else failed+=(app); fi
            }
        fi
        if [ "$stopped" -eq 1 ]; then
            echo "gate: FAILED at a check, named above, which ends the gate at once${failed:+ (after the test step failure of: ${failed[*]})}" >&2
            exit 3
        fi
        if [ "${#failed[@]}" -ne 0 ]; then
            echo "gate: FAILED: in the ${failed[*]} gate, its steps named above" >&2
            exit 1
        fi
        echo "gate: OK"
        ;;
    *) echo "usage: scripts/gate.sh [--checks | passed]" >&2; exit 2 ;;
esac
