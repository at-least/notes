#!/bin/sh
# Deploy on lab: notes.service (dotfiles nixos/lab/services.nix) runs ~/go/bin/notes as newlix, as ferry.service
# runs ~/go/bin/ferry. Docker was dropped 2026-11-25 (user: 「notes 應該不需要docker才對」): the server is one static
# pure-Go binary.
set -eu
cd "$(dirname "$0")/../server"
go build -trimpath -o "$HOME/go/bin/notes" .
sudo systemctl restart notes
systemctl is-active notes
