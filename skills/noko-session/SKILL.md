---
name: noko-session
description: Inspect and manage workflow sessions with noko.
---

# noko session

Inspect and manage workflow sessions: `list`, `latest`, `status`, `logs`, `progress`, `health`, `step-runs`, `export`, `monitor`, `resume`, `rerun`, `continue`, `handover`, `prune`, and `reconcile`. Use `noko session <action> --help` for operands and options; `prune` operates on the configured database and does not accept `--scope`.

Example: `noko session list --output json`. Exit 0 is success, 1 operational failure, 2 usage/configuration, 5 handover suspended. See `noko run --skill` and `noko loop --skill`.

## Command-specific options

The following options are action-specific; consult action help for operands, value types, and defaults.

- `noko session reconcile`: `--scope`, `--working-dir`, `--session`, `--apply`, `--output`, `--abandoned-after-hours`.
- `noko session monitor`: `--workflow`, `--max-output-age-seconds`, `--scope`, `--working-dir`, `--timeout-seconds`, `--output`.
- `noko session handover`: `--scope`, `--working-dir`, `--reason`, `--task`, `--sink`, `--output`.
- `noko session rerun`: `--scope`, `--output`, `--mock-scenario`, `--max-steps`, `--preserve-history`.
- `noko session resume`: `--scope`, `--output`, `--mock-scenario`, `--max-steps`, `--retry-failed-step`, `--acknowledge-interrupted`, `--cancel-interrupted`.
- `noko session continue`: `--scope`, `--output`, `--mock-scenario`, `--message-json`, `--message-file`.
- `noko session list`: `--output`, `--status`, `--limit`, `--workflow`, `--scope`.
- `noko session status`: `--output`.
- `noko session progress`: `--output`, `--include-children`, `--follow`, `--poll-interval`.
- `noko session health`: `--output`.
- `noko session latest`: `--workflow`, `--scope`, `--output`.
- `noko session step-runs`: `--output`.
- `noko session export`: `--output`.
- `noko session logs`: `--output`.
- `noko session prune`: `--memory-root`, `--workflow-id`, `--retention-hours`, `--max-payload-bytes`, `--max-families`, `--dry-run`, `--output`.
