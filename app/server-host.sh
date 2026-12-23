#!/bin/sh
# The first build phase of both apps (app/project.yml): no app is built without the host of the server it asks. Debug's
# host is in app/project.yml. Release's is in a file of the user's machines alone, as the repository is public, and is
# given to xcodebuild as a word: a build goes on with the old value of an -xcconfig whose text changed (Xcode 27.2,
# 2026-12-24).
set -eu
configuration=${CONFIGURATION:?Xcode gives it to a build phase}
host=${NOTES_SERVER_HOST:-}
fix='have the line "NOTES_SERVER_HOST = <the host alone, with no https://>" in ~/dotfiles/config/notes/server.xcconfig, and give xcodebuild the word NOTES_SERVER_HOST="$(sed -n "s/^NOTES_SERVER_HOST = //p" ~/dotfiles/config/notes/server.xcconfig)"'
case $host in
  '')
    echo "error: the build setting NOTES_SERVER_HOST is empty, so this $configuration build has no server to ask: $fix"
    exit 1
    ;;
  *[!A-Za-z0-9.-]*)
    echo "error: the build setting NOTES_SERVER_HOST is \"$host\", which is no host alone: $fix"
    exit 1
    ;;
  *) echo "note: this $configuration build asks $host" ;;
esac
