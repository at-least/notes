#!/bin/sh
# Builds the server's release binary, the file that is deployed: with the Swift runtime linked in, as its unit has no
# toolchain at its path, and stamped with HEAD's commit, which it says when it listens. The gate runs this (one-gate.json,
# the step release) and tests the file; scripts/deploy.sh installs that very file.
set -eu
cd "$(dirname "$0")/../server"
revision=$(git rev-parse HEAD)
echo "building notes from $revision"
# In a build folder of its own: in the debug build's, each of the two has the other begin anew (45 s for 3, measured
# 2026-12-24 with Swift 6.4.3)
NOTES_REVISION="$revision" swift build --scratch-path .build/deployed -c release --product notes --static-swift-stdlib
