#!/bin/sh
# Runs on boss: installs the release binary that the gate built and tested for HEAD's commit, restarts the unit, and asks
# the server whether it is that commit's. It builds nothing: one-gate shipped refuses files that are not HEAD's and a tree
# that no full run passed for on this machine, and says the run that mends it.
#
# However it ends, but by a SIGKILL, it leaves a row in deploys.tsv: the time in UTC, the commit, the step it had reached,
# its exit status, and whether the commit's file was in place by then.
set -eu
cd "$(dirname "$0")/.."

installed="$HOME/.local/bin/notes"
records="$HOME/.local/state/notes/deploys.tsv"
mkdir -p "$HOME/.local/state/notes" "$HOME/.local/bin"
began=$(date +%s)
revision=$(git rev-parse HEAD)
folder=$(mktemp -d)
# Where one-gate shipped puts it: the path that one-gate.json's "ships" names
file="$folder/server/.build/deployed/release/notes"
step=begin

record() {
  status=$?
  trap - EXIT
  trap '' HUP INT TERM
  # The files are asked and not the step, which says no more than that the install had begun
  place="not in place"
  if cmp -s "$file" "$installed"; then place="in place"; fi
  time=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  printf '%s\t%s\t%s\t%s\t%s\n' "$time" "$revision" "$step" "$status" "$place" >>"$records"
  rm -rf "$folder"
  now=$(date +%s)
  took=$((now - began))
  if [ "$status" -eq 0 ]; then
    echo "deploy: $revision is deployed, in ${took}s"
  else
    echo "deploy: failed at the step $step with status $status after ${took}s, $revision's file $place" >&2
  fi
  exit "$status"
}
trap record EXIT
# A shell that a signal ends runs no EXIT trap by itself
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

begin() {
  step=$1
  echo "deploy: $step: $2"
}

# The log of the unit's newest start, and of no start before it
log_of_the_start() {
  journalctl --unit notes --invocation=0 --output cat --no-pager "$@"
}

fail() {
  echo "deploy: $1; the log of this start:" >&2
  log_of_the_start --lines 20 >&2 || echo "deploy: journalctl gave none" >&2
  exit 1
}

echo "deploy: begins with $revision"

begin take "the file that the gate built and tested"
one-gate shipped "$folder"

begin install "$installed"
# Under another name first: a rename puts it in place whole or not at all
install -m 755 "$file" "$installed.new"
mv "$installed.new" "$installed"

begin restart "the unit notes"
sudo systemctl restart notes

# The restart returns before the server listens: curl asks a refused connection again for up to 10 s. A server that found no
# database does not listen
begin health "http://127.0.0.1:8790/healthz"
curl -fsS --max-time 30 --retry 10 --retry-connrefused --retry-delay 1 http://127.0.0.1:8790/healthz ||
  fail "the server did not answer"

begin commit "the start's listening line is to name $revision"
said=""
# The line may reach the journal after the answer reached curl
for _ in 1 2 3 4 5; do
  said=$(log_of_the_start --grep 'epoch [0-9a-f]+ listening on') && break
  sleep 1
done
echo "$said"
case "$said" in
  *"built from $revision") ;;
  *) fail "the start named another commit, or none" ;;
esac
