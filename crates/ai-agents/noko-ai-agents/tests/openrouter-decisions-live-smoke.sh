#!/bin/sh
# Opt in with kinko exec --env OPENROUTER_API_KEY -- env NOKO_TEST_LIVE_OPENROUTER=1 mise run --quiet live:openrouter-decisions
set -u
printf '%s\n' 'COMMAND: sh crates/ai-agents/noko-ai-agents/tests/openrouter-decisions-live-smoke.sh'
if [ "${NOKO_TEST_LIVE_OPENROUTER:-}" != 1 ]; then
    printf '%s\n' 'SKIPPED (NOKO_TEST_LIVE_OPENROUTER is not 1)' 'EXIT_STATUS=0'
    exit 0
fi
printf '%s\n' "COMMAND: CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=pass mise exec -- cargo nextest run --locked --offline --no-capture -p noko-ai-agents -E 'test(/openrouter_decisions_live/)'"
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=pass mise exec -- cargo nextest run --locked --offline --no-capture -p noko-ai-agents -E 'test(/openrouter_decisions_live/)'
status=$?
printf 'EXIT_STATUS=%s\n' "$status"
exit "$status"
