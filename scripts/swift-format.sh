#!/usr/bin/env bash
# swift-format over the Swift files under the given folders, with the repo's .swift-format: `lint` (the gate) or `format`
# (rewrites in place). A generated file (first line "Code generated ... DO NOT EDIT") is left out.
set -euo pipefail
mode=$1
shift
files=()
while IFS= read -r f; do
  head -n 1 "$f" | grep -q 'Code generated .* DO NOT EDIT' || files+=("$f")
done < <(find "$@" -name '*.swift' -not -path '*/.build/*' -not -path '*/build/*' -not -path '*/DerivedData/*' \
  -not -path '*/SourcePackages/*' | sort)
case $mode in
  lint) xcrun swift-format lint --strict --parallel "${files[@]}" ;;
  format) xcrun swift-format format --in-place --parallel "${files[@]}" ;;
  *) echo "usage: scripts/swift-format.sh lint|format <folder>..." >&2; exit 2 ;;
esac
