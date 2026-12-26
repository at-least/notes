#!/usr/bin/env bash
# scripts/fetch-release.sh <worker> <folder>
#
# Run on boss: brings the release binary that one-gate test --all built and tested on the worker for HEAD's commit here, as
# <folder>/notes. Whatever needs that file here takes it by this script alone: scripts/deploy.sh, and the line that makes
# the database (PLAN.md, 2. Deploy). It builds nothing, and gives no file but one that passed: one-gate shipped refuses on
# the worker files that are not HEAD's and a tree that no full run passed for there.
set -euo pipefail

# A folder of this script's own, below the worktree that on-worker has on the worker. Its rm -rf below empties this folder at
# each run, and nothing else there: the builds beside it are what the next gate builds on. Git ignores it, as every .build
shipped=server/.build/shipped
# Where one-gate shipped puts the file in there: the path that one-gate.json's "ships" names
release=server/.build/deployed/release/notes

refuse() {
  echo "fetch-release: $1" >&2
  exit "${2:-1}"
}

if [[ $# != 2 || -z "$1" || -z "$2" ]]; then
  refuse "it is given two words that are not empty, the worker on which one-gate test --all passed for this commit and the folder that the file goes into, and was given $#: scripts/fetch-release.sh worker1 <folder>" 2
fi
worker=$1
folder=$(cd "$2" && pwd) || refuse "$2 is no folder that the file can go into: make it, then run this again" 2
cd "$(dirname "$0")/.."
commit=$(git rev-parse HEAD)
changed=$(git status --porcelain)
[[ -z "$changed" ]] ||
  refuse "$PWD holds what is not committed (git status --porcelain lists it), and the file is a commit's: commit it or put it away, then run this again"

# What the worker runs, in its worktree's root: each $ in it is for the shell there. Its status 3 is a refusal of one-gate
# shipped's, whatever status that ended with. The command is written on one line, as on-worker prints the command it was given
# within a line of its own, which one of several lines would break. What the command prints is of several lines
gives_the_file=$(
  cat <<'THERE'
rm -rf "$1" && mkdir -p "$1" && { one-gate shipped "$PWD/$1" || exit 3; } && sha256sum "$PWD/$1/$2"
THERE
)

echo "fetch-release: the file of $commit is asked of $worker"
# What the worker prints is shown as it comes, and kept for the line that sha256sum prints there: the sum is so this run's
# own, and a file that another run puts in its place before it is here is told by it
status=0
exec 3>&1
said=$(
  on-worker --on "$worker" sh -c "$gives_the_file" sh "$shipped" "$release" |
    while IFS= read -r line; do
      printf '%s\n' "$line" >&3
      printf '%s\n' "$line"
    done
) || status=$?
case $status in
  0) ;;
  3) refuse "one-gate shipped gave no file on $worker, in its words above. Where no run of one-gate test --all passed there for $commit: on-worker --on $worker one-gate test --all, then run this again" ;;
  255) refuse "$worker was not reached, or the connection to it broke, as on-worker says above: run this again once ssh $worker is answered, or name the other worker, once on-worker --on <that worker> one-gate test --all has passed there" ;;
  *) refuse "on-worker --on $worker ended with $status, for what stands above: mend that, then run this again" ;;
esac
[[ "$said" =~ (^|$'\n')([0-9a-f]{64})\ \ (/[^$'\n']+) ]] ||
  refuse "on-worker ended with 0 and printed no line of sha256sum's, a sum and a path: look at what stands above, and at dotfiles bin/on-machine for what it does with a program's output"
there=${BASH_REMATCH[2]}
path=${BASH_REMATCH[3]}

file=$folder/notes
rsync -a "$worker:$path" "$file" ||
  refuse "rsync did not bring $worker:$path here, for what it says above: mend that, then run this again"
here=$(sha256sum "$file")
here=${here%% *}
if [[ "$here" != "$there" ]]; then
  rm -f "$file"
  refuse "the file that came is not the one that $worker gave, and is deleted: its sha256 is $here here and was $there there. Another run of this script may have put its own in the place: run this again once that has ended"
fi
echo "fetch-release: $file is the file of $commit from $worker:$path, sha256 $there there and $here here, in ${SECONDS}s"
