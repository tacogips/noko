---
name: noko-model
description: List and inspect model catalog entries.
---

# noko model

```text
noko model list [--provider ID] [--output text|json]
noko model show ID [--output text|json]
```

Examples: `noko model list --output json`, `noko model show MODEL_ID`. See `noko provider --skill`.

## Configuration and exit status

Operational commands use `~/.config/noko/config.toml` (or `$XDG_CONFIG_HOME/noko/config.toml`) and may access configured storage or services. Invalid configuration fails admission with exit 2. `noko model --skill` and recognized nested `--skill` requests print this skill without config admission or runtime side effects. Exit 0 means success, 2 means invalid usage or configuration, and 1 generally means an operational failure; command or child execution can return a more specific status. See `noko --skill` for global conventions.
