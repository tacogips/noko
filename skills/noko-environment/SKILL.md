---
name: noko-environment
description: Inspect or reload an instance environment.
---

# noko environment

```text
noko environment {status|reload} [--instance ID] [--profile PROFILE] [--server URL] [--auth-token-file FILE] [--output json]
```

No positional identity is accepted; use `--instance` to select one. `--server` selects the service endpoint. Example: `noko environment status --instance demo --output json`. See `noko instance --skill`.

## Configuration and exit status

Operational commands use `~/.config/noko/config.toml` (or `$XDG_CONFIG_HOME/noko/config.toml`) and may access configured storage or services. Invalid configuration fails admission with exit 2. `noko environment --skill` and recognized nested `--skill` requests print this skill without config admission or runtime side effects. Exit 0 means success, 2 means invalid usage or configuration, and 1 generally means an operational failure; command or child execution can return a more specific status. See `noko --skill` for global conventions.
