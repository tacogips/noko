---
name: noko-loop
description: Run and inspect loop sessions with noko.
---

# noko loop

Manage loop sessions with `list`, `start`, `status`, `history`, `stats`, `evidence`, `gates`, `diff`, `regress`, `findings`, `promote`, `recover`, and `baseline set|show|clear`. `start` uses workflow execution options; `recover` selects `--from-step` or `--from-gate`. `baseline set` requires `--session` and accepts `--note` and `--force`.

Example: `noko loop list --output json`. Exit 0 is success, 1 failure, 2 usage/configuration, 3 loop gate, 4 no evidence. See `noko run --skill` and `noko session --skill`.

## Command-specific options

The following options are action-specific; consult action help for operands, value types, and defaults.

- `noko loop status`: takes a session ID; no action-specific runtime options.
- `noko loop evidence`: takes a session ID; no action-specific runtime options.
- `noko loop gates`: `--check`, `--output`, `--gate`.
- `noko loop recover`: `--from-step`, `--from-gate`.
- `noko loop list`: `--status`, `--limit`, `--output`, `--workflow`, `--gate-decision`.
- `noko loop history`: `--workflow`, `--status`, `--gate-decision`, `--limit`, `--output`.
- `noko loop stats`: `--limit`.
- `noko loop diff`: `--baseline`.
- `noko loop findings`: no catalogued options.
- `noko loop start`: `--var`, `--variables`, `--variables-file`, `--node-patch`, `--instance`, `--instance-scope`, `--save-instance`, `--mock-scenario`, `--output`, `--max-steps`, `--max-concurrency`, `--max-loop-iterations`, `--disable-default-loop-guard`, `--default-timeout-ms`, `--timeout-ms`, `--working-dir`, `--scope`, `--stall-recovery`, `--no-stall-recovery`, `--stall-check-interval-seconds`, `--stall-threshold-seconds`, `--stall-nudge-grace-seconds`, `--stall-strategy`, `--stall-nudge-prompt`, `--stall-max-nudges`, `--stall-max-handover-restarts`, `--resume-session-id`, `--entry-step`, `--agent-silence-warning-ms`, `--agent-silence-monitor-interval-ms`.
- `noko loop promote`: `--scope`.
- `noko loop baseline`: no catalogued options.
- `noko loop regress`: no catalogued options.
- `noko loop baseline set`: `--session`, `--note`, `--force`.
- `noko loop baseline show`: no action-specific runtime options.
- `noko loop baseline clear`: no action-specific runtime options.
