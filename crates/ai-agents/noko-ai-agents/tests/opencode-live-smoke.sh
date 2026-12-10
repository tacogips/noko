#!/bin/sh
# Run from the repository root with credentials injected by kinko.
set -eu
trap 'status=$?; printf "EXIT_STATUS=%s\n" "$status"' EXIT
# Exercise the same candidate loop without invoking binaries or the network.
run_candidates() {
    status=1
    pass_count=0
    for candidate in $candidates; do
        case "$candidate" in *:free) ;; *) continue ;; esac
        if run_candidate "$candidate"; then
            status=0
            pass_count=$((pass_count + 1))
            break
        fi
    done
    printf 'PASS_COUNT=%s\n' "$pass_count"
}
if [ "${NOKO_LIVE_DRY_RUN:-}" = 1 ]; then
    candidates='openrouter/example/first:free openrouter/example/second:free'
    run_candidate() { printf 'TRY=%s\n' "$1"; [ "$1" = 'openrouter/example/second:free' ]; }
    run_candidates
    exit "$status"
fi
if [ "${NOKO_LIVE_OPENCODE:-}" != 1 ] || [ -z "${OPENROUTER_API_KEY:-}" ]; then
    printf '%s\n' 'SKIP: live opt-in and credential required' 'PASS_COUNT=0'
    exit 0
fi
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../../../.." && pwd)
cd "$root"
evidence="$root/target/IMPL-07/evidence/P11-OR-OPENCODE-LIVE"
mkdir -p "$evidence"
binary=$(mise which opencode)
case "$binary" in /*) [ -x "$binary" ] ;; *) false ;; esac || { printf '%s\n' 'Invalid OpenCode executable'; exit 1; }
printf '%s\n' "$binary" > "$evidence/opencode-binary-path"
if [ -z "${NOKO_LIVE_OPENCODE_MODEL:-}" ]; then
    candidates=$(mise exec -- opencode models openrouter | awk '/^openrouter\/[^[:space:]]+:free$/ {print}')
else
    candidates=$NOKO_LIVE_OPENCODE_MODEL
fi
[ -n "$candidates" ] || { printf '%s\n' 'SKIP: no free OpenRouter model available' 'PASS_COUNT=0'; exit 0; }
# Reject characters that could alter the curl config; the credential is never an argument.
case "$OPENROUTER_API_KEY" in *[!a-zA-Z0-9_-]*) printf '%s\n' 'Invalid credential format'; exit 1 ;; esac
key_usage() {
    response=$(printf 'header = "Authorization: Bearer %s"\n' "$OPENROUTER_API_KEY" | curl --silent --show-error --fail --config - https://openrouter.ai/api/v1/key) || return 1
    printf '%s' "$response" | python3 -c 'import json,sys,math; x=json.load(sys.stdin)["data"]["usage"]; assert isinstance(x,(int,float)) and not isinstance(x,bool) and math.isfinite(x) and x >= 0; print(x)'
}
# ACP does not expose per-response usage.cost. Free models and key usage bracketing
# provide the available slice-level cost guard; account-wide concurrent usage counts.
before=$(key_usage)
rm -f "$evidence/result.json"
export NOKO_LIVE_OPENCODE_BUDGET_GUARD=1
run_candidate() {
    case "$1" in openrouter/*/*:free) ;; *) return 1 ;; esac
    NOKO_LIVE_OPENCODE_MODEL=$1
    export NOKO_LIVE_OPENCODE_MODEL
    CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=pass NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-ai-agents -E 'test(/opencode_live_smoke/)'
}
run_candidates
after=$(key_usage) || { printf '%s\n' 'Could not read post-run usage'; exit 1; }
python3 - "$evidence/result.json" "$before" "$after" "$status" <<'PY'
import json, math, os, sys
path, before, after, status = sys.argv[1:]
before, after = float(before), float(after)
delta = after - before
if not math.isfinite(delta) or delta < 0:
    raise SystemExit('Invalid key usage delta')
data = {}
if os.path.exists(path):
    with open(path) as f:
        data = json.load(f)
data.update(key_usage_before=before, key_usage_after=after, cost_total=delta,
            request_count=2 if status == '0' else None)
with open(path, 'w') as f:
    json.dump(data, f, indent=2)
    f.write('\n')
if delta > 0.50:
    raise SystemExit('Slice cost exceeded 0.50 credits')
PY
exit "$status"
