#!/bin/sh
# Run from a fresh checkout with initialized submodules and full Git history.
set -eu
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch" MISE_JOBS=1
trap 'python3 -B -c "import shutil,sys;shutil.rmtree(sys.argv[1])" "$scratch"' EXIT
# noko:raven prepares the per-checkout link before any verification writes.
mise run noko:raven
output=$(.raven/raven home)
test "$output" -ef .raven || exit 1
mise exec -- python -B scripts/migration/test_expiration.py
mise exec -- python -B scripts/migration/test_recovery.py
mise exec -- python -B scripts/migration/test_queue.py
mise exec -- python -B scripts/migration/test_verify.py
mise exec -- python -B scripts/migration/durable.py
