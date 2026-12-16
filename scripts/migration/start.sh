#!/bin/sh
# Run from a fresh checkout with initialized submodules and full Git history.
set -eu
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch" MISE_JOBS=1
trap 'python3 -B -c "import shutil,sys;shutil.rmtree(sys.argv[1])" "$scratch"' EXIT
mkdir -p .raven/reference
riela_source=${RIELA_SOURCE:-../riela}
git -C "$riela_source" archive --output="$scratch/riela.tar" 627cecc50f3877a9713f8f1dfd81c9e1d657236b Sources/RielaCore Sources/RielaSQLite Sources/RielaGraphQL Sources/RielaAdapters
tar -xf "$scratch/riela.tar" -C .raven/reference
git archive --output="$scratch/reference.tar" a5e62e1aa6e2420f1a24de437dcba95ebf516340 crates/core/noko-session crates/core/noko-store-sqlite crates/core/noko-workflow crates/core/noko-runner design-docs impl-plans src/commands/session src/commands/workflow crates/ai-agents crates/services/noko-adapter
tar -xf "$scratch/reference.tar" -C .raven/reference
mise run noko:raven
mise exec -- python -B scripts/migration/test_queue.py
mise exec -- python -B scripts/migration/durable.py
