#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== swift-format lint"
scripts/swift-format.sh lint

echo "== swift build (server)"
(cd server && swift build)

echo "== swift test (server)"
(cd server && swift test)

# Support.swift, the harness, makes the store the server serves; a test's own file goes in through HTTP alone.
if grep -rnE --exclude=Support.swift '@testable|Store\(path:|store\.(putNote|deleteNote|putKeyring|keyring|changes)\(|SQLiteDatabase\(|import OneDB' server/Tests/AcceptanceTests/; then
    echo "a test in AcceptanceTests reaches past the server's HTTP entry point" >&2
    exit 1
fi

# swift build takes one --product: given two on a line it builds the last alone (seen on lab, 2026-12-13: the
# rehearsal binary was built, the deployed one was not)
if grep -rnE 'swift build[^|;&]*--product[^|;&]*--product' scripts server/Tests app/NotesCore/Tests; then
    echo "a swift build names two products: only the last is built; one build per product" >&2
    exit 1
fi

if grep -rnIE --exclude-dir=.build '[(]user 20|[(]user$|[(]audit 20' server scripts PLAN.md CLAUDE.md README.md; then
    echo "a dated record of a decision stands where a test should hold it" >&2
    exit 1
fi
