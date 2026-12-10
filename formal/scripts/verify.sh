#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."
status=0
coverage_log=$(mktemp)
audit_log=$(mktemp)
trap 'rm -f "$coverage_log" "$audit_log"' EXIT
mise exec -- lake build NokoSpec Oracle Oracle.Coverage noko-oracle || status=1
python3 scripts/scan-sources.py || status=1
python3 scripts/test-scan-sources.py || status=1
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
manifest_stale=false
if mise exec -- env CARGO_TERM_QUIET=true cargo build --locked --offline -p noko-formal-harness --bin noko-formal-vectors; then
    mise exec -- env CARGO_TERM_QUIET=true cargo run --locked --offline -q -p noko-formal-harness --bin noko-formal-vectors -- verify-manifest || { manifest_stale=true; status=1; }
else
    manifest_stale=unavailable
    status=1
fi
registry_drift=false
if mise exec -- env CARGO_TERM_QUIET=true cargo nextest run -p noko-formal-harness --locked --offline --no-run; then
    mise exec -- env CARGO_TERM_QUIET=true NOKO_FORMAL_ORACLE=1 NEXTEST_STATUS_LEVEL=pass NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-formal-harness --locked --offline -E 'test(live_registry_matches_snapshot)' || { registry_drift=true; status=1; }
else
    registry_drift=unavailable
    status=1
fi
printf 'VERIFY-SUMMARY coverage_missing_modules=%s audit_violations=%s manifest_stale=%s registry_drift=%s\n' "${coverage_missing:-none}" "${audit_violations:-none}" "$manifest_stale" "$registry_drift"
exit "$status"
