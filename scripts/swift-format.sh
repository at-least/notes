#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
usage() { echo "usage: scripts/swift-format.sh lint|format" >&2; exit 2; }
[ $# -eq 1 ] || usage
files=()
while IFS= read -r f; do files+=("$f"); done < <(find app server -name '*.swift' -not -path '*/.build/*' -not -path '*/build/*' -not -path '*/DerivedData/*' \
  -not -path '*/SourcePackages/*' -not -path '*/.swiftpm/*' | sort)
# The formatter is Xcode's on the mini and the toolchain's own on lab
if command -v xcrun >/dev/null; then swift_format=(xcrun swift-format); else swift_format=(swift-format); fi
case $1 in
  lint) "${swift_format[@]}" lint --strict --parallel "${files[@]}" ;;
  format) "${swift_format[@]}" format --in-place --parallel "${files[@]}" ;;
  *) usage ;;
esac
