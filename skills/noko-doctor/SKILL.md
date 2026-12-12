---
name: noko-doctor
description: Inspect storage health and usage.
---

# noko doctor

## Usage

`noko doctor [storage] [--scope user|project|all] [--working-dir PATH] [--top N] [--output text|json]` reports storage health. Scope defaults to `user`, top to 20, and output to text.

Example: `noko doctor storage --scope all --output json`.

## Exit codes

`0` success; `1` runtime failure; `2` invalid arguments or configuration; `3` low storage.

Use `noko doctor --skill` or a standalone nested command followed by `--skill` for this document; it bypasses configuration admission and has no runtime side effects. Normal operations use the configured paths and reject invalid configuration with exit 2. See `noko config --skill`.
