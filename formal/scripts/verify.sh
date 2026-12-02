#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."
status=0
coverage_log=$(mktemp)
audit_log=$(mktemp)
trap 'rm -f "$coverage_log" "$audit_log"' EXIT
mise exec -- lake build NokoSpec Oracle noko-oracle || status=1
python3 scripts/scan-sources.py || status=1
coverage_status=0
bash scripts/coverage.sh all >"$coverage_log" 2>&1 || { coverage_status=$?; status=1; }
cat "$coverage_log"
bash scripts/audit-fixture.sh || status=1
audit_status=0
mise exec -- lake env lean Audit.lean >"$audit_log" 2>&1 || { audit_status=$?; status=1; }
cat "$audit_log"
coverage_missing=$(awk '/MISSING / {print $2}' "$coverage_log" | sort -u | paste -sd, -)
if [[ $coverage_status != 0 && -z "$coverage_missing" ]]; then coverage_missing=unavailable; fi
audit_violations=$(sed -nE 's/.*(disallowed_axiom:|custom_axiom:|implemented_by:|unsafe:|extern:) /\1 /p' "$audit_log" | paste -sd';' -)
if [[ $audit_status != 0 && -z "$audit_violations" ]]; then audit_violations=unavailable; fi
printf 'VERIFY-SUMMARY coverage_missing_modules=%s audit_violations=%s\n' "${coverage_missing:-none}" "${audit_violations:-none}"
exit "$status"
