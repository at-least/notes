#!/bin/sh
set -e
cd "$(dirname "$0")/../server"
go tool golangci-lint run ./...
go test -count=1 ./...
if grep -nE 'openStore|store\.' acceptance_test.go; then
	echo "acceptance_test.go names store internals" >&2
	exit 1
fi
if grep -nE '[(]user 20|[(]user$|6b-[0-9]|[(]audit 20' ./*.go ./*.txt .golangci.yml; then
	echo "a dated record of a decision stands where a test should hold it" >&2
	exit 1
fi
go tool golangci-lint run --build-tags acc ./...
go test -count=1 -tags acc ./...
