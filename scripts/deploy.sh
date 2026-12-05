#!/bin/sh
# notes.service (dotfiles nixos/lab/services.nix) runs ~/go/bin/notes.
set -eu
cd "$(dirname "$0")/../server"
go build -trimpath -o "$HOME/go/bin/notes" .
sudo systemctl restart notes
systemctl is-active notes
