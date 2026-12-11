#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
export MISE_GLOBAL_CONFIG_FILE="$root/mise.toml"
export PATH="$(dirname "$(cd "$root" && mise which lake)"):$PATH"
work=$(mktemp -d "${TMPDIR:-/tmp}/noko-integrity.XXXXXXXX")
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
mkdir "$work/formal"
# Copy the sources and existing offline Lake dependencies; never modify the checkout.
cp -R "$root/formal/." "$work/formal/"
cd "$work/formal"
expect_scan_failure() {
  local label=$1 file=$2 output=$work/scan.log rc=0
  python3 scripts/scan-sources.py "$file" >"$output" 2>&1 || rc=$?
  if [[ $rc == 0 ]]; then echo "$label unexpectedly passed" >&2; exit 1; fi
}
python3 scripts/scan-sources.py NokoSpec.lean
printf '\nexample : True := by\n  sorry\n' >> NokoSpec.lean
expect_scan_failure sorry NokoSpec.lean
grep -Fq 'forbidden sorry' "$work/scan.log" || { cat "$work/scan.log"; exit 1; }
cp "$root/formal/NokoSpec.lean" NokoSpec.lean
python3 scripts/scan-sources.py NokoSpec.lean
printf '\nexample : True := by\n  admit\n' >> NokoSpec.lean
expect_scan_failure admit NokoSpec.lean
grep -Fq 'forbidden admit' "$work/scan.log" || { cat "$work/scan.log"; exit 1; }
cp "$root/formal/NokoSpec.lean" NokoSpec.lean
# Test file permissions where meaningful; privileged users can always read it,
# so use a directory target to exercise the scanner error path in that case.
printf 'example : True := trivial\n' > unreadable-target
chmod 000 unreadable-target
if [[ -r unreadable-target ]]; then
  chmod 600 unreadable-target
  rm unreadable-target
  mkdir unreadable-target
fi
expect_scan_failure unreadable unreadable-target
if ! grep -Eq 'IsADirectoryError|PermissionError|OSError' "$work/scan.log"; then
  echo 'unreadable target did not produce a scanner error' >&2; exit 1
fi
if ! bash scripts/audit-fixture.sh >"$work/fixture.log" 2>&1; then
  cat "$work/fixture.log"; exit 1
fi
if ! grep -Fq 'implemented_by: NokoSpec.AuditFixture.model -> NokoSpec.AuditFixture.implementation' "$work/fixture.log"; then
  cat "$work/fixture.log"; exit 1
fi
python3 - <<'PY'
from pathlib import Path
p = Path('Audit.lean')
s = p.read_text().replace('open Lean in', 'namespace NokoSpec.IntegritySelftest\naxiom injected : False\ntheorem dependsOnInjected : False := injected\nend NokoSpec.IntegritySelftest\n\nopen Lean in')
p.write_text(s)
PY
rc=0
mise exec -- lake env lean Audit.lean >"$work/axiom.log" 2>&1 || rc=$?
if [[ $rc == 0 ]] || ! grep -Fq 'disallowed_axiom: NokoSpec.IntegritySelftest.dependsOnInjected' "$work/axiom.log"; then
  cat "$work/axiom.log"; echo 'Check A did not reject injected axiom dependency' >&2; exit 1
fi
echo 'Integrity self-tests passed: sorry, admit, scanner error, implemented_by, Check A'
