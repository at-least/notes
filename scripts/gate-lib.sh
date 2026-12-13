# Sourced by this repo's gates: the steps a run is made of, and what a run leaves behind.
#
# A check (format, build, a rule) ends the gate where it fails: it takes seconds to mend, and what follows needs it.
# A test step that fails is named and the next test step runs: one run shows every failure. The gate's last line
# names every test step that failed, and nothing is recorded unless every step passed; then the tree is, so that a
# change whose tree is in the record is merged on it and not gated again (global CLAUDE.md, "Commits and pushes").
# scripts/gate-lib-test.sh holds each of these.

: "${GATE_RECORD:=$HOME/.cache/notes-gate/passes.tsv}"

GATE_FAILED=()
GATE_STOPPED_AT=""

# check <name> <command...>: a format, build or rule check.
gate_check() {
    local name=$1
    shift
    if "$@"; then
        echo "== $name: OK"
        return
    fi
    GATE_STOPPED_AT=$name
    exit 1
}

# test <name> <command...>: a test step. It runs to its end, and what it prints is what its failure says.
gate_test() {
    local name=$1
    shift
    echo "== $name"
    if "$@"; then
        echo "== $name: OK"
    else
        echo "== $name: FAILED" >&2
        GATE_FAILED+=("$name")
    fi
}

# Ends a run that was asked for its checks alone (`--checks`): the test steps are the gate's alone to run.
gate_checks_done() {
    GATE_STOPPED_AT=checks-only
    echo "checks: OK (the test steps are the gate's to run)"
    exit 0
}

# Ends the gate: the run's last line names every test step that failed, or says OK and records the tree. A check
# that failed ends it with status 3, a test step with 1, so that scripts/gate.sh, which runs both gates, knows
# when to stop the whole run at once.
gate_finish() {
    local status=${1:-$?}
    if [ "$GATE_STOPPED_AT" = checks-only ]; then
        exit "$status"
    fi
    if [ -n "$GATE_STOPPED_AT" ]; then
        echo "$GATE_NAME gate: FAILED at the check \"$GATE_STOPPED_AT\", which ends the gate at once" >&2
        exit 3
    fi
    if [ "${#GATE_FAILED[@]}" -ne 0 ]; then
        local failed
        failed=$(printf '%s, ' "${GATE_FAILED[@]}")
        echo "$GATE_NAME gate: FAILED: ${failed%, }" >&2
        exit 1
    fi
    if [ "$status" -ne 0 ]; then
        echo "$GATE_NAME gate: FAILED: a step ended the run with status $status" >&2
        exit 1
    fi
    mkdir -p "$(dirname "$GATE_RECORD")"
    printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$GATE_NAME" "$(gate_tree)" "$PWD" >> "$GATE_RECORD"
    echo "$GATE_NAME gate: OK"
}

# The tree of what is in the working copy, uncommitted work included: read through an index of the run's own, so
# the checkout's index is left as it was.
gate_tree() {
    local index
    index=$(mktemp -t notes-gate-index.XXXXXX)
    rm -f "$index"
    GIT_INDEX_FILE=$index git read-tree HEAD
    GIT_INDEX_FILE=$index git add -A
    GIT_INDEX_FILE=$index git write-tree
    rm -f "$index"
}

# Whether gate `1` passed on the tree `2` names, or on the working copy's when none is given.
gate_recorded() {
    local tree=${2:-$(gate_tree)}
    [ -n "$tree" ] && [ -f "$GATE_RECORD" ] &&
        awk -F'\t' -v gate="$1" -v tree="$tree" '$2 == gate && $3 == tree { found = 1 } END { exit !found }' "$GATE_RECORD"
}
