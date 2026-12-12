---
name: noko-events
description: Validate, emit, inspect, and replay events and schedules.
---

# noko events

```text
noko events {validate|emit|list|replay|serve|replies|schedules} [arguments] [options]
noko events schedules {list|inspect ID|cancel ID} [options]
```

`emit` and `replay` require an identity. Options include `--scope project|user|all|auto`, `--output json|jsonl|text|table`, `--event-file`, `--file`, `--mock-scenario`, `--dry-run`, `--status dispatched|skipped|failed`, `--limit` (1-1000), `--read-only`, and `--runtime-environment-channel`. For `serve`, the limit counts processed events including suppressed events. Configure the event root using `paths.event_root` in config.toml.

Examples: `noko events list --output json`, `noko events schedules list`.

## Configuration and exit status

Operational commands use `~/.config/noko/config.toml` (or `$XDG_CONFIG_HOME/noko/config.toml`) and may access configured storage or services. Invalid configuration fails admission with exit 2. `noko events --skill` and recognized nested `--skill` requests print this skill without config admission or runtime side effects. Exit 0 means success, 2 means invalid usage or configuration, and 1 generally means an operational failure; command or child execution can return a more specific status. See `noko --skill` for global conventions.
