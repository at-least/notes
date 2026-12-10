#!/bin/sh
set -eu
cd "$(dirname "$0")/../server"
go build -trimpath -o "$HOME/go/bin/notes" .
sudo systemctl restart notes
# The restart returns before the server listens: curl retries a refused connection for up to 10 s.
health=0
result=$(curl -fsS --retry 10 --retry-connrefused --retry-delay 1 http://127.0.0.1:8790/healthz) || health=$?
if [ "$health" -ne 0 ]; then result="curl exit $health"; fi
echo "$result"
tree=clean
if [ -n "$(git status --porcelain)" ]; then tree=dirty; fi
mkdir -p "$HOME/.local/state/notes"
printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(git rev-parse HEAD)" "$tree" "$result" >> "$HOME/.local/state/notes/deploys.tsv"
exit "$health"
