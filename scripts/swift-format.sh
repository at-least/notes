#!/usr/bin/env bash
set -euo pipefail
mode=$1
shift
files=()
while IFS= read -r f; do files+=("$f"); done < <(find "$@" -name '*.swift' -not -path '*/.build/*' -not -path '*/build/*' -not -path '*/DerivedData/*' \
  -not -path '*/SourcePackages/*' | sort)
case $mode in
  lint) xcrun swift-format lint --strict --parallel "${files[@]}" ;;
  format) xcrun swift-format format --in-place --parallel "${files[@]}" ;;
  *) echo "usage: scripts/swift-format.sh lint|format <folder>..." >&2; exit 2 ;;
esac
