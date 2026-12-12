---
name: noko-gc
description: Collect expired results, messages, and logs.
---

# noko gc

## Usage

`noko gc [--scope user|project|all] [--working-dir PATH] [--dry-run] [--output text|json]` uses the single configured database and artifact root. Scope defaults to `all`. Retention limits are `--results-max-age-days`, `--results-max-total-bytes`, `--messages-max-age-days`, `--messages-max-total-bytes`, `--logs-max-age-days`, and `--logs-max-total-bytes`. Artifacts not owned by the store are skipped and remain pending.

Example: `noko gc --dry-run --output json`.

## Exit codes

`0` success; `1` runtime failure; `2` invalid arguments or configuration.

Use `noko gc --skill` or a standalone nested command followed by `--skill` for this document; it bypasses configuration admission and has no runtime side effects. Normal operations use the configured paths and reject invalid configuration with exit 2. See `noko config --skill`.
