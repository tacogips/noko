---
name: noko-drone
description: Inspect, answer, cancel, and approve delegated work.
---

# noko drone

```text
noko drone list [--topic <slug>] [--status <status>] [--output text|json]
noko drone status <id> [--follow] [--output text|json] [--export-workflow <dir>]
noko drone answer <id> --request <rid> (--option <id> | --text <text>)
noko drone cancel <id>
noko drone approve <proposal-id> [--reject]
```

List status values are `queued`, `running`, `waiting`, `stalled`, `disconnected`, `completed`, `failed`, and `cancelled`. Export applies to generated workflows.

```sh
noko drone list --output json
noko drone answer drone-id --request request-id --text "Proceed"
```

See `noko send --skill` to initiate work.

## Operation and exit codes

Operational commands use the configured runtime and may access the database or services. Invalid configuration or usage exits 2; execution failure exits 1; success exits 0. `noko drone --skill` and recognized nested command paths followed by `--skill` print this embedded guide without config admission or runtime side effects. See `noko --skill` for global configuration and exit codes.
