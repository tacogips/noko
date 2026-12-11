#!/usr/bin/env bash
set -euo pipefail
source_dir="$work/history-source"
cp -R "$riela_checkout/examples/worker-only-single-step" "$source_dir"
"$riela_bin" workflow register "$source_dir" --mutable --working-dir "$work/workspace" --output json > "$work/history-register.json"
mkdir -p "$work/output/d-history"
cp -R "$HOME/.riela/workflow-history/worker-only-single-step" "$work/output/d-history/history"
printf '%s\n' '{"noko_to_riela": "unobservable: no supported Riela command was identified for reading a Noko-written snapshot"}' > "$work/output/d-history/directions.json"
