#!/bin/sh
# Run only with kinko-injected OPENROUTER_API_KEY and explicit opt-in.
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
if [ "${NOKO_LIVE_PI:-}" != 1 ] || [ -z "${OPENROUTER_API_KEY:-}" ]; then
    printf '%s\n' 'SKIP: live opt-in and credential required' 'PASS_COUNT=0'
    exit 0
fi
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../../../.." && pwd)
cd "$root"
evidence="$root/target/IMPL-07/evidence/P11-OR-PI-LIVE"
mkdir -p "$evidence"
if [ -z "${NOKO_LIVE_PI_MODEL:-}" ]; then
    candidates=$(mise exec -- opencode models openrouter | awk '/^openrouter\/[^[:space:]]+:free$/ {sub(/^openrouter\//, ""); print}')
else
    candidates=$NOKO_LIVE_PI_MODEL
fi
[ -n "$candidates" ] || { printf '%s\n' 'SKIP: no free OpenRouter model available' 'PASS_COUNT=0'; exit 0; }

# Only sanitized numeric accounting fields leave this process; the key is
# passed to curl on stdin and never appears in argv or evidence.
key_usage() {
    python3 -c '
import json, os, subprocess, sys
try:
    p = subprocess.run(["curl", "--fail", "--silent", "--show-error", "--header", "@-", "https://openrouter.ai/api/v1/key"], input="Authorization: Bearer " + os.environ["OPENROUTER_API_KEY"] + "\n", text=True, capture_output=True, check=True)
    data = json.loads(p.stdout)["data"]
    usage, limit = data["usage"], data.get("limit")
    if isinstance(usage, bool) or not isinstance(usage, (int, float)) or (limit is not None and (isinstance(limit, bool) or not isinstance(limit, (int, float)))):
        raise ValueError("invalid accounting fields")
    print(json.dumps({"usage": usage, "limit": limit}, allow_nan=False))
except Exception:
    print("Unable to read OpenRouter key accounting", file=sys.stderr)
    sys.exit(1)
'
}
rm -f "$evidence/result.json"
before=$(key_usage)
# shellcheck disable=SC2329
finish() {
    status=$?
    trap - EXIT
    if after=$(key_usage); then
        if ! python3 - "$evidence/result.json" "$before" "$after" "$NOKO_LIVE_PI_MODEL" <<'PY'
import json, os, sys
path, before, after, model = sys.argv[1:]
before, after = json.loads(before), json.loads(after)
delta = after["usage"] - before["usage"]
try:
    with open(path) as f:
        result = json.load(f)
except FileNotFoundError:
    result = {}
result.update(model=model, key_usage_before=before, key_usage_after=after,
              key_usage_delta=delta)
with open(path, "w") as f:
    json.dump(result, f, indent=2, allow_nan=False)
    f.write("\n")
cost = result.get("per_response_cost_usd")
if isinstance(cost, bool) or not isinstance(cost, (int, float)) or not 0 <= cost <= 0.50:
    print("Per-response cost is missing or outside the permitted range", file=sys.stderr)
    sys.exit(1)
if delta < 0 or delta > 0.50:
    print("Key usage delta is outside the permitted range", file=sys.stderr)
    sys.exit(1)
PY
        then status=1; fi
    else
        status=1
    fi
    printf "EXIT_STATUS=%s\n" "$status"
    exit "$status"
}
trap finish EXIT

# Require both per-response cost and key-usage bracketing within the budget.
# A free model is mandatory as an additional guard.
export NOKO_LIVE_PI_BUDGET_GUARD=1
NOKO_LIVE_PI_MODEL=''
run_candidate() {
    NOKO_LIVE_PI_MODEL=$1
    export NOKO_LIVE_PI_MODEL
    CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=pass NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-ai-agents --test integration -E 'test(/^pi_live::/)'
}
run_candidates
exit "$status"
