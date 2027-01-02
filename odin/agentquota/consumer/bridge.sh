#!/bin/sh
[ "$1" = quota-read ] || exit 13
case "$2:$3" in
 claude:oauth) printf '%s' '{"five_hour":{"utilization":0,"resets_at":null},"seven_day":{"utilization":125,"resets_at":"1970-01-01T00:00:02Z"},"extra_usage":{"is_enabled":true,"used_credits":125}}' ;;
 codex:wham) printf '%s' '{"rate_limit":{"primary_window":{"used_percent":25,"limit_window_seconds":18000,"reset_after_seconds":60}},"credits":{"unlimited":true,"balance":"12.5"}}' ;;
 codex:session) printf '%s' '{"observed_ms":1000,"primary":{"used_percent":100,"window_minutes":300,"resets_in_seconds":60}}' ;;
 gemini:status|antigravity:status) printf '%s' '{"product":"antigravity","quota":{"gemini-5h":{"remaining_fraction":0.25}}}' ;;
 muse:allowance) printf '%s' '{"allowance":{"observedAtMs":1000,"five_hour":{"used_percent":0}}}' ;;
 kiro:text) printf '%s' 'Trial credits: 25/100' ;;
 *) exit 13 ;;
esac
