---
name: noko-storage
description: Inspect and compact storage or reclaim container storage.
---

# noko storage

## Usage

- `noko storage compact [--apply] [--allow-live-vacuum] [--memory-root PATH] [--kv-root PATH] [--cache-root PATH] [--output text|json]` previews compaction unless `--apply` is set.
- `noko storage container [--reclaim] [--keep-storage-mib N] [--working-dir PATH] [--output text|json]` inspects or reclaims container storage. `--keep-storage-mib` requires `--reclaim` and a value from 1 through 10485760.

Example: `noko storage compact --output json`.

## Exit codes

`0` success; `1` runtime failure; `2` invalid arguments or configuration; `3` low storage.

Use `noko storage --skill` or a standalone nested command followed by `--skill` for this document; it bypasses configuration admission and has no runtime side effects. Normal operations use the configured paths and reject invalid configuration with exit 2. See `noko config --skill`.
