#!/bin/sh
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d /private/tmp/nk-pi-finish-XXXXXX)
trap 'find "$tmp" -delete' EXIT
cat > "$tmp/mise" <<'STUB'
#!/bin/sh
case "$*" in *'opencode models'*) printf '%s\n' 'openrouter/example/model:free' ;; esac
exit 0
STUB
cat > "$tmp/python3" <<'STUB'
#!/bin/sh
printf '%s\n' '{"usage": 0, "limit": 1}'
STUB
chmod +x "$tmp/mise" "$tmp/python3"
output=$(PATH="$tmp:$PATH" NOKO_LIVE_PI=1 OPENROUTER_API_KEY=synthetic sh "$root/crates/ai-agents/noko-ai-agents/tests/pi-live-smoke.sh")
printf '%s\n' "$output"
[ "$(printf '%s\n' "$output" | grep -c '^EXIT_STATUS=0$')" -eq 1 ]
