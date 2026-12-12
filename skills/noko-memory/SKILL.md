---
name: noko-memory
description: Manage workflow memory records and their history.
---

# noko memory

## Usage

`noko memory <operation> <memory-id> [options]` supports `save`, `update`, `load`, `search`, `metadata`, `tags`, `related-ids`, `history`, `show-version`, `restore-version`, `retire-history`, `undo`, and `redo`.

`save` and `update` require `--workflow-id` and exactly one of `--payload-json` or `--payload-file`; `update` also needs `--record-id`. Query operations use `--workflow-id` except `metadata`; `load` and `search` accept `--match`, `--tag`, `--related-id`, `--limit`, and `--max-payload-bytes`. History and version operations require `--record-id`; show and restore also need `--version`. Restore, undo, and redo require `--expected-head-version`. `retire-history` requires an absolute `--memory-root`, plus `--record-id`, `--workflow-id`, `--node-id`, `--tag`, `--expected-head-version`, and `--through-version`; use `--dry-run` to preview. Use `noko memory <operation> --help` for operation-specific options.

Example: `noko memory load notes --workflow-id example --limit 10`.

## Exit codes

`0` success; `1` runtime failure; `2` invalid arguments or configuration.

Use `noko memory --skill` or a standalone nested command followed by `--skill` for this document; it bypasses configuration admission and has no runtime side effects. Normal operations use the configured paths and reject invalid configuration with exit 2. See `noko config --skill`.
