---
name: noko-cache
description: Manage scoped cache entries and maintenance.
---

# noko cache

## Usage

`noko cache <operation> <cache-id> [options]` supports `configure`, `put`, `get`, `keys`, `protect`, `reconcile`, `delete`, and `prune`. `noko cache maintain --cache-ids-file <file> [--max-duration-seconds N]` uses a list instead of an ID.

`configure` accepts `--ttl-seconds` (default 86400) and `--max-bytes` (default 268435456). `put` requires `--scope` and either `--entries-file` or `--key`, `--fetched-at`, and `--payload-file`. `get` requires `--scope` and `--key` or `--keys-file`. `keys` requires `--scope`; `protect` and `delete` require `--scope` and either `--entries-file` or `--key` with `--expected-revision`. `reconcile` requires `--scope` and `--references-file`. Input JSON files can be `-` for stdin. `--cache-root` and `--output` are available; inspect each operation's `--help` for its options.

Example: `noko cache configure sample --ttl-seconds 3600`.

## Exit codes

`0` success; `1` runtime failure; `2` invalid arguments or configuration.

Use `noko cache --skill` or a standalone nested command followed by `--skill` for this document; it bypasses configuration admission and has no runtime side effects. Normal operations use the configured paths and reject invalid configuration with exit 2. See `noko config --skill`.
