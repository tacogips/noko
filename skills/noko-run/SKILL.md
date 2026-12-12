---
name: noko-run
description: Run a registered workflow with noko.
---

# noko run

Run a registered workflow ID from the configured database. Operational commands require valid configuration.

`noko run <workflow> [options]` accepts `--var KEY=VALUE`, `--variables JSON|@FILE`, `--variables-file FILE`, `--output text|json|jsonl`, `--scope project|user`, `--working-dir DIR`, `--endpoint URL`, `--auth-token TOKEN`, and `--auth-token-env VAR`. Control execution with `--max-steps`, `--max-loop-iterations`, `--max-concurrency`, `--default-timeout-ms`, `--timeout-ms`, `--entry-step`, `--node-patch`, `--attach NODE=PATH[:ROLE]`, `--instance`, `--instance-scope`, and `--save-instance`.

Stall controls are `--stall-recovery`, `--no-stall-recovery`, `--stall-check-interval-seconds`, `--stall-threshold-seconds`, `--stall-nudge-grace-seconds`, `--stall-strategy nudge|rerun`, `--stall-nudge-prompt`, `--stall-max-nudges`, and `--stall-max-handover-restarts`. Resume with `--resume-session-id ID`; `--retry-failed-step` or `--acknowledge-interrupted ID` requires a resumed session. `--allow-git-push` requires `--allow-git-commit`; both are off by default and apply locally. `--topic` requires `--endpoint`, but topic launches are currently rejected.

Example: `noko run example --var name=value --output json`. Exit codes: 0 success, 1 failure, 2 usage/configuration, 5 handover suspended. See `noko session --skill`.
