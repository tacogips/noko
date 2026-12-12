---
name: noko-routine
description: Create and manage scheduled routines.
---

# noko routine

```text
noko routine create --name NAME --task TASK --workflow WORKFLOW (--schedule SCHEDULE | --every INTERVAL) [options]
noko routine list [--status STATUS] [--limit N] [--output json]
noko routine {inspect|enable|disable|complete|delete} ID [options]
noko routine set-overlap-policy ID (--overlap-policy POLICY | --clear-overlap-policy) [options]
```

Create also accepts `--completion-criteria`, `--timezone`, `--deactivate-workflow-on-completion`, `--instruction`, `--working-dir`, `--overlap-policy`, `--max-queued-runs`, and `--max-concurrent-runs`. Complete accepts `--note`; overlap settings accept the two maximum options. The routine interface returns JSON results and errors. Example: `noko routine list --output json`. See `noko workflow --skill`.

## Configuration and exit status

Operational commands use `~/.config/noko/config.toml` (or `$XDG_CONFIG_HOME/noko/config.toml`) and may access configured storage or services. Invalid configuration fails admission with exit 2. `noko routine --skill` and recognized nested `--skill` requests print this skill without config admission or runtime side effects. Exit 0 means success, 2 means invalid usage or configuration, and 1 generally means an operational failure; command or child execution can return a more specific status. See `noko --skill` for global conventions.
