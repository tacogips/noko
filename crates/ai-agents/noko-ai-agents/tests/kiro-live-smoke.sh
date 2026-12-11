#!/bin/sh
# Run from the repository root. For a live run, set NOKO_LIVE_KIRO=1 and
# NOKO_LIVE_KIRO_LAUNCHER to an absolute trusted launcher that execs kiro-cli.
set -u
printf '%s\n' 'COMMAND: sh crates/ai-agents/noko-ai-agents/tests/kiro-live-smoke.sh'
if [ "${NOKO_LIVE_KIRO:-}" != 1 ]; then
    printf '%s\n' 'SKIPPED (NOKO_LIVE_KIRO is not 1)' 'EXIT_STATUS=0'
    exit 0
fi
printf '%s\n' 'COMMAND: CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=pass mise exec -- cargo nextest run --locked --offline -p noko-ai-agents -E test(/kiro_live_smoke/)'
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=pass mise exec -- cargo nextest run --locked --offline -p noko-ai-agents -E 'test(/kiro_live_smoke/)'
status=$?
printf 'EXIT_STATUS=%s\n' "$status"
exit "$status"
