#!/bin/sh
# Stage 1 gate, run on lab (global CLAUDE.md: Go projects gate on gofumpt/vet/
# staticcheck/errcheck/test). gofumpt, staticcheck and errcheck are tool
# directives in go.mod (go tool ...).
set -e
cd "$(dirname "$0")/../server"
fmt="$(go tool gofumpt -l .)"
if [ -n "$fmt" ]; then
    echo "gofumpt -l .:" >&2
    echo "$fmt" >&2
    exit 1
fi
go vet ./...
go tool staticcheck ./...
go tool errcheck -blank -exclude errcheck_excludes.txt ./...
go test -count=1 ./...
