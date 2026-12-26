#!/bin/sh
# scripts/deploy.sh <worker>
#
# Runs on boss: installs the release binary that the gate built and tested on the worker for HEAD's commit, stops the unit and
# starts it, and asks the server whether it is that commit's. It builds nothing: scripts/fetch-release.sh brings the file, and
# refuses where there is none to bring. It ends no server that alone may have the last saves: where the files of the one that
# runs are not at their paths any more, or its /healthz is no 200, or either cannot be seen, it stops before it installs
# anything. And it starts none after an end with the status 90 before the steps that the server's line names are taken.
#
# However it ends, but by a SIGKILL, it leaves a row in deploys.tsv: the time in UTC, the commit or "unknown", the step it
# had reached, its exit status, and whether the commit's file was in place by then: "in place", "not in place", or "not
# compared" where no file was brought here to compare the installed one with. Where the step is "take", the line of
# scripts/fetch-release.sh above the last one says why: the gate gave none, the worker was not reached, the copy broke off or
# another.
set -eu

installed="$HOME/.local/bin/notes"
records="$HOME/.local/state/notes/deploys.tsv"
# The path that the program opens (Words.swift), which a test compares
database=/srv/db/notes/notes.db
# How a server ends whose database was refused, was damaged or lost its files (EndStatus.swift), which a test compares
refused=90
began=$(date +%s)
step=none
revision=""
folder=""
file=""
unfinished=""
# What the last line says of the server, once this has stopped it
server_is=""

record() {
  status=$?
  trap - EXIT
  trap '' HUP INT TERM PIPE
  unwritten=""
  # The files are asked and not the step, which says no more than that the install had begun
  if [ ! -f "$file" ]; then
    place="not compared"
  elif cmp -s "$file" "$installed"; then
    place="in place"
  else
    place="not in place"
  fi
  time=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  printf '%s\t%s\t%s\t%s\t%s\n' "$time" "${revision:-unknown}" "$step" "$status" "$place" >>"$records" ||
    unwritten=", and its row could not be written to $records"
  rm -rf "$folder" || unwritten="$unwritten, and $folder could not be removed"
  rm -f "$unfinished" || unwritten="$unwritten, and $unfinished could not be removed"
  now=$(date +%s)
  took=$((now - began))
  if [ "$status" -eq 0 ]; then
    said="$revision is deployed, in ${took}s"
  else
    said="failed at the step $step with status $status after ${took}s, the file of ${revision:-an unknown commit} $place$server_is"
  fi
  # Where nobody reads the output any more, the row has said it
  echo "deploy: $said$unwritten" >&2 || :
  exit "$status"
}
trap record EXIT
# A shell that a signal ends runs no EXIT trap by itself. SIGPIPE comes where whoever read the output is gone
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 141' PIPE
trap 'exit 143' TERM

begin() {
  step=$1
  echo "deploy: $step: $2"
}

# The log of the unit's newest start, and of no start before it
log_of_the_start() {
  journalctl --unit notes --invocation=0 --output cat --no-pager "$@"
}

fail() {
  echo "deploy: $1; the log of the unit's newest start:" >&2
  log_of_the_start --lines 20 >&2 || echo "deploy: journalctl gave none" >&2
  exit 1
}

# The status that curl prints of one GET /healthz, and curl's own failure where no answer came
health() {
  curl -sS --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:8790/healthz
}

# Sets not_to_be_started to why the unit is to stay ended, or to nothing. systemd keeps the status of the last end after
# `systemctl reset-failed` too, or may, as systemctl(1) names the state "failed" alone as reset for certain: so once a person
# has taken the steps, the state is what says it, "inactive" then
look_at_the_last_end() {
  not_to_be_started=""
  if ! last=$(systemctl show --property ExecMainStatus --value notes) ||
    ! state=$(systemctl show --property ActiveState --value notes) || [ -z "$last" ] || [ -z "$state" ]; then
    not_to_be_started="how the unit's server ended last cannot be told, as systemctl show gave no status or no state"
  elif [ "$last" = "$refused" ] && [ "$state" != inactive ]; then
    not_to_be_started="the unit's server ended last with the status $refused, as its database was refused, was damaged or lost its files"
  fi
}

the_way_on="Start nothing, and move nothing, before the steps are taken that the server's last line below links to. Then run: sudo systemctl reset-failed notes, and this again"

begin prepare "the folders it writes into, HEAD's commit, and the worker it is given"
mkdir -p "$(dirname "$records")" "$(dirname "$installed")"
cd "$(dirname "$0")/.."
revision=$(git rev-parse HEAD)
if [ $# -ne 1 ] || [ -z "$1" ]; then
  echo "deploy: it is given one word that is not empty, the worker on which one-gate test --all passed for this commit, and was given $#: scripts/deploy.sh worker1" >&2
  exit 2
fi
folder=$(mktemp -d)

begin take "the file that the gate built and tested on $1 for $revision"
file="$folder/notes"
scripts/fetch-release.sh "$1" "$folder"

# SQLite keeps the last saves in the -wal, and a file that was deleted or moved under the server is gone, or left out, with its
# end. A file is told by the numbers of its disk and its own: /proc names a moved one by its new path
not_to_be_ended() {
  echo "deploy: $1. Nothing was installed, and the server was left as it is. It alone may have the last saves: do not stop, restart or end it, and move nothing, before the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database are taken" >&2
  exit 1
}

# The server's own look comes last: it has met too what the numbers and the size do not show, as a file that was emptied and has
# bytes again, or another file that was at the path for a time. A server that was built before that look (2026-12-26) answers
# 200 whatever it met, and closes its database as it is stopped: for such a one the numbers and the size are all there is, and
# the 200 says only that it answers
begin look "whether the server that runs has the files of $database open still, and is well by its own look"
server=$(systemctl show --property MainPID --value notes) ||
  not_to_be_ended "whether the unit notes runs a server cannot be told, as systemctl show failed"
case $server in
  0)
    look_at_the_last_end
    [ -z "$not_to_be_started" ] || fail "$not_to_be_started. Nothing was installed. $the_way_on"
    echo "deploy: the unit notes runs no server, so there is none to look at, and its last end does not keep it from a start"
    ;;
  '' | *[!0-9]*) not_to_be_ended "whether the unit notes runs a server cannot be told, as systemctl show gave \"$server\" for its process" ;;
  *)
    # A connection of the server's can close between the list and the look: stat then says so of that one, and gives the rest
    open=$(stat -L -c '%d:%i' "/proc/$server/fd/"*) || :
    [ -n "$open" ] || not_to_be_ended "which files the server, process $server, has open cannot be seen"
    for path in "$database" "$database-wal" "$database-shm"; do
      there=$(stat -L -c '%d:%i' "$path") ||
        not_to_be_ended "$path cannot be looked at, or is not there, as stat says above, and the server, process $server, is to have it open"
      printf '%s\n' "$open" | grep -qxF "$there" ||
        not_to_be_ended "the file at $path is not one that the server, process $server, has open"
    done
    bytes=$(stat -L -c '%s' "$database") || not_to_be_ended "the size of $database cannot be told"
    [ "$bytes" != 0 ] || not_to_be_ended "the file at $database is empty"
    # Once: a server that does not answer now is looked at by a person, and is not asked until it does
    answer=$(health) || not_to_be_ended "the server, process $server, did not answer GET /healthz, as curl says above"
    [ "$answer" = 200 ] || not_to_be_ended "the server, process $server, answered GET /healthz with $answer, and its line in the journal says why: journalctl --unit notes --grep 'do not stop, restart or end it'"
    echo "deploy: the server, process $server, has the three files at their paths open, the database of $bytes bytes, and is well by its own look"
    ;;
esac

begin install "$installed"
# Under another name first: a rename puts it in place whole or not at all. Where it comes to none, the end takes it away
unfinished="$installed.new"
install -m 755 "$file" "$unfinished"
mv "$unfinished" "$installed"

# Not a restart: a file can have been lost since the look, and a server that meets that as it ends says it by its status alone
begin stop "the server of the unit notes"
sudo systemctl stop notes
server_is=". The server was stopped, and no start of the new one is known to have gone well"
look_at_the_last_end
if [ -n "$not_to_be_started" ]; then
  server_is=". The old server is ended, and the new one was not started"
  fail "$not_to_be_started. The new file is installed and was not started. $the_way_on"
fi

begin start "the unit notes"
sudo systemctl start notes
server_is=""

# The start returns before the server listens, which may take the ten seconds that its store waits for a lock. A try that is
# refused or gets no answer in 5 s is made again after a second, and none is begun once 20 s are over: this ends within 26 s,
# whatever the server does. An answer ends it, whichever it is: a server does not get well by being asked again. One that found
# no database does not listen
begin health "http://127.0.0.1:8790/healthz"
answer=""
asked=$(date +%s)
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  answer=$(health) && break
  answer=""
  now=$(date +%s)
  [ $((now - asked)) -lt 20 ] || break
  sleep 1
done
case $answer in
  200) echo "deploy: the server answered 200" ;;
  '') fail "the server did not answer, as curl says above" ;;
  500) fail "the new server answered 500: its database is damaged or lost its files since the start. It alone may have the last saves: do not stop, restart or end it, and move nothing, before the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database are taken" ;;
  *) fail "the server answered $answer, and not 200" ;;
esac

begin commit "the start's listening line is to name $revision"
said=""
# The line may reach the journal after the answer reached curl
for _ in 1 2 3 4 5; do
  said=$(log_of_the_start --grep 'epoch [0-9a-f]+ listening on') && break
  sleep 1
done
echo "$said"
case "$said" in
  *"built from $revision") ;;
  *) fail "the start named another commit, or none" ;;
esac
