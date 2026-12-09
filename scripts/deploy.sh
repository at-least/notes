#!/bin/sh
set -eu
cd "$(dirname "$0")/../server"
go build -trimpath -o "$HOME/go/bin/notes" .
sudo systemctl restart notes
health=0
state=$(systemctl is-active notes) || health=$?
echo "$state"
tree=clean
if [ -n "$(git status --porcelain)" ]; then tree=dirty; fi
mkdir -p "$HOME/.local/state/notes"
printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(git rev-parse HEAD)" "$tree" "$state" >> "$HOME/.local/state/notes/deploys.tsv"
exit "$health"
