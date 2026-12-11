#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mise exec -- lake build Oracle.Audit
output=$(mktemp)
trap 'rm -f "$output"' EXIT
if mise exec -- lake env lean NokoSpec/AuditFixture.lean >"$output" 2>&1; then
  cat "$output"
  echo 'fixture unexpectedly passed' >&2
  exit 1
else
  rc=$?
fi
cat "$output"
[[ "$rc" == 1 ]]
grep -Fx 'Check A axioms on model_zero: []' "$output"
grep -F 'implemented_by: NokoSpec.AuditFixture.model -> NokoSpec.AuditFixture.implementation' "$output"
echo "Expected fixture exit: $rc"
if mise exec -- lake env lean NokoSpec/AuditFixturePrivate.lean >"$output" 2>&1; then
  cat "$output"
  echo 'private fixture unexpectedly passed' >&2
  exit 1
else
  rc=$?
fi
cat "$output"
[[ "$rc" == 1 ]]
grep -F 'custom_axiom: NokoSpec.AuditFixturePrivate.hiddenAxiom (private)' "$output"
grep -F 'disallowed_axiom: NokoSpec.AuditFixturePrivate.hiddenTheorem (private)' "$output"
echo "Expected private fixture exit: $rc"
