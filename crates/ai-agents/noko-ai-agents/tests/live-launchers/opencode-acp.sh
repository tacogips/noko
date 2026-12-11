#!/bin/sh
# This is not a confinement boundary; it exists only for the owner's live smoke.
set -eu
repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/../../../../.." && pwd)
path_file="$repo_root/target/IMPL-07/evidence/P11-OR-OPENCODE-LIVE/opencode-binary-path"
[ -f "$path_file" ] || { printf '%s\n' 'OpenCode executable path has not been resolved' >&2; exit 1; }
IFS= read -r binary < "$path_file"
case "$binary" in /*) [ -x "$binary" ] ;; *) false ;; esac || { printf '%s\n' 'Invalid OpenCode executable path' >&2; exit 1; }
if [ "${1:-}" = --resolve-only ]; then
    printf '%s\n' 'OpenCode executable resolved'
    exit 0
fi
home_root="$repo_root/target/IMPL-07/evidence/P11-OR-OPENCODE-LIVE/home"
mkdir -p "$home_root"
HOME=$(mktemp -d "$home_root/run.XXXXXXXX")
XDG_CONFIG_HOME="$HOME/config"
XDG_DATA_HOME="$HOME/data"
XDG_CACHE_HOME="$HOME/cache"
XDG_STATE_HOME="$HOME/state"
export HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME
exec "$binary" acp
