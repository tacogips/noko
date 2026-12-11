#!/usr/bin/env bash
# Source inside the guest. The marker is created by guest-setup.sh.
if [[ -f "$HOME/.noko-target-on-guest-disk" ]]; then
  export CARGO_TARGET_DIR="$HOME/noko-target/target"
  export CARGO_BUILD_BUILD_DIR="$HOME/noko-target/build"
  export SCCACHE_DIR="$HOME/noko-target/sccache"
else
  export CARGO_TARGET_DIR=/mnt/noko-build/target
  export CARGO_BUILD_BUILD_DIR=/mnt/noko-build/build
  export SCCACHE_DIR=/mnt/noko-build/sccache
fi
export CARGO_TERM_QUIET=true
