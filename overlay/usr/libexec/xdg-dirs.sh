#!/bin/sh
# Create the standard home directories under their Linux names, whatever the
# locale is, and write ~/.config/user-dirs.dirs if the account has none.
#
# Runs from /etc/xdg/autostart/10-xdg-dirs.desktop at every login. mkdir -p
# makes the directory half idempotent; the config is written only when absent, so
# a user who edited it keeps their own edit.
set -eu
for name in Desktop Documents Downloads Music Pictures Projects Public Templates Videos; do
    mkdir -p "$HOME/$name"
done
cfg="$HOME/.config/user-dirs.dirs"
if [ ! -f "$cfg" ]; then
    mkdir -p "$HOME/.config"
    cat > "$cfg" <<'DIRS'
XDG_DESKTOP_DIR="$HOME/Desktop"
XDG_DOCUMENTS_DIR="$HOME/Documents"
XDG_DOWNLOAD_DIR="$HOME/Downloads"
XDG_MUSIC_DIR="$HOME/Music"
XDG_PICTURES_DIR="$HOME/Pictures"
XDG_PROJECTS_DIR="$HOME/Projects"
XDG_PUBLICSHARE_DIR="$HOME/Public"
XDG_TEMPLATES_DIR="$HOME/Templates"
XDG_VIDEOS_DIR="$HOME/Videos"
DIRS
fi
