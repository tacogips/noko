#!/usr/bin/env bash
# Format only the Rust files changed in the working tree.
#
# Runs from the Claude Code Stop hook. A bare `cargo fmt` resolves
# `cargo metadata` for the whole workspace on every turn, which takes over a
# minute on a large workspace under memory pressure. This script exits
# immediately when no .rs file changed and otherwise calls rustfmt directly on
# the changed files, skipping cargo metadata entirely.
set -euo pipefail

root=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
cd "$root"

files=()
while IFS= read -r -d '' path; do
  [[ -f "$path" ]] && files+=("$path")
done < <(
  {
    git diff --name-only -z --diff-filter=d HEAD -- '*.rs' 2>/dev/null || true
    git ls-files --others --exclude-standard -z -- '*.rs'
  } | sort -zu
)

((${#files[@]})) || exit 0

edition=$(sed -nE 's/^[[:space:]]*edition[[:space:]]*=[[:space:]]*"([0-9]{4})".*/\1/p' Cargo.toml 2>/dev/null | head -n 1)
exec rustfmt --edition "${edition:-2024}" -- "${files[@]}"
