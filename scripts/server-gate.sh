#!/bin/sh
# Stage 1 gate, run on lab (global CLAUDE.md: Go projects gate on gofmt/vet/
# staticcheck/test). Run from anywhere: cd server, go tool staticcheck needs
# the tool directive in go.mod (go get -tool golang.org/x/tools/cmd/staticcheck).
set -e
cd "$(dirname "$0")/../server"
fmt="$(gofmt -l .)"
if [ -n "$fmt" ]; then
    echo "gofmt -l .:" >&2
    echo "$fmt" >&2
    exit 1
fi
go vet ./...
go tool staticcheck ./...
go test -count=1 ./...
