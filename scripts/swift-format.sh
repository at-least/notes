#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
usage() { echo "usage: scripts/swift-format.sh lint|format" >&2; exit 2; }
[ $# -eq 1 ] || usage
files=()
while IFS= read -r f; do files+=("$f"); done < <(find app -name '*.swift' -not -path '*/.build/*' -not -path '*/build/*' -not -path '*/DerivedData/*' \
  -not -path '*/SourcePackages/*' | sort)
case $1 in
  lint) xcrun swift-format lint --strict --parallel "${files[@]}" ;;
  format) xcrun swift-format format --in-place --parallel "${files[@]}" ;;
  *) usage ;;
esac
