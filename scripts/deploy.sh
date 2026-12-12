#!/bin/sh
# Runs on lab: builds the server's release binary from this checkout, installs it and restarts the unit.
set -eu
cd "$(dirname "$0")/../server"
revision=$(git rev-parse HEAD)
# The Swift runtime is linked into the binary: the unit then needs no toolchain at its path.
NOTES_REVISION="$revision" swift build -c release --product notes --static-swift-stdlib
bin="$(swift build -c release --product notes --static-swift-stdlib --show-bin-path)"
# The binary says the commit it was built from, and needs no library this machine lacks.
strings "$bin/notes" | grep -qxF "$revision" || { echo "the binary was not stamped with $revision" >&2; exit 1; }
missing=$(ldd "$bin/notes" | grep -c "not found" || true)
[ "$missing" = 0 ] || { echo "the binary needs $missing libraries lab lacks:" >&2; ldd "$bin/notes" | grep "not found" >&2; exit 1; }
install -d "$HOME/.local/bin"
install -m 755 "$bin/notes" "$HOME/.local/bin/notes"
sudo systemctl restart notes
# The restart returns before the server listens: curl retries a refused connection for up to 10 s.
health=0
result=$(curl -fsS --retry 10 --retry-connrefused --retry-delay 1 http://127.0.0.1:8790/healthz) || health=$?
if [ "$health" -ne 0 ]; then result="curl exit $health"; fi
echo "$result"
tree=clean
if [ -n "$(git status --porcelain -- server scripts)" ]; then tree=dirty; fi
mkdir -p "$HOME/.local/state/notes"
printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$revision" "$tree" "$result" >> "$HOME/.local/state/notes/deploys.tsv"
exit "$health"
