#!/bin/sh
# This live-test launcher is not a confinement boundary.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../../../.." && pwd)
PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin
export PATH
# The driver starts with an empty environment; recover the account home only
# long enough for mise to locate its installation, before isolating pi's home.
HOME=$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')
export HOME
cd "$root"
binary=$(mise which pi)
case "$binary" in /*) [ -x "$binary" ] ;; *) false ;; esac || exit 1
home_root="$root/target/IMPL-07/evidence/P11-OR-PI-LIVE/home"
mkdir -p "$home_root"
HOME=$(mktemp -d "$home_root/run.XXXXXXXX")
PI_CODING_AGENT_DIR="$HOME/pi"
XDG_CONFIG_HOME="$HOME/config"
XDG_DATA_HOME="$HOME/data"
XDG_CACHE_HOME="$HOME/cache"
XDG_STATE_HOME="$HOME/state"
export HOME PI_CODING_AGENT_DIR XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME
printf '%s\n' "$$" > "$root/target/IMPL-07/evidence/P11-OR-PI-LIVE/pi.pid"
exec "$binary" "$@"
