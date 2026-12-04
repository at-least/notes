#!/bin/sh
# Server gate, run on lab.
set -e
cd "$(dirname "$0")/../server"
go tool golangci-lint run ./...
# The acc tag compiles the acceptance tests instead of the unit ones, so
# each run exercises one suite alone.
go test -count=1 ./...
# The acceptance tests enter only through the HTTP API: the file names no
# store, no openStore, no database handle. A hit here means a test that
# asserts how the server is made moved into the wrong file.
if grep -nE 'openStore|store\.' acceptance_test.go; then
	echo "acceptance_test.go names store internals" >&2
	exit 1
fi
# No dated record of a decision where a test holds it (scripts/app-gate.sh says why).
if grep -nE '[(]user 20|[(]user$|6b-[0-9]|[(]audit 20' ./*.go ./*.txt .golangci.yml; then
	echo "a dated record of a decision stands where a test should hold it" >&2
	exit 1
fi
go tool golangci-lint run --build-tags acc ./...
go test -count=1 -tags acc ./...
