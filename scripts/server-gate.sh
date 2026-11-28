#!/bin/sh
# Server gate, run on lab: everything the old separate tools held (gofumpt,
# go vet, staticcheck, errcheck -blank) plus exhaustive, errorlint, nilerr,
# rowserrcheck, sqlclosecheck and forbidigo, all through golangci-lint v2
# (global CLAUDE.md, "Go projects": one .golangci.yml; the switch reproduced
# the old tools' results first — zero findings on this source).
set -e
cd "$(dirname "$0")/../server"
go tool golangci-lint run ./...
go test -count=1 ./...
