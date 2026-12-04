#!/bin/sh
# Deploy on lab: notes.service (dotfiles nixos/lab/services.nix) runs ~/go/bin/notes as newlix, as ferry.service
# runs ~/go/bin/ferry. No Docker: the server is one static
# pure-Go binary.
set -eu
cd "$(dirname "$0")/../server"
go build -trimpath -o "$HOME/go/bin/notes" .
sudo systemctl restart notes
systemctl is-active notes
