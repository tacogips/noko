---
name: noko-provider
description: Manage provider catalog entries.
---

# noko provider

```text
noko provider list [--output text|json]
noko provider {show|remove} ID
noko provider refresh [ID]
noko provider add ID --driver DRIVER [--api-key-env NAME] [--model MODEL] [--label TEXT]
noko provider save ID --driver DRIVER [--kind KIND] [--base-url URL] [--api-key-env NAME] [--model MODEL] [--label TEXT]
noko provider update ID [--api-key-env NAME] [--label TEXT] [--model MODEL] [--clear-custom-models]
```

`add` also accepts `--id ID` instead of a positional ID. `--model` and `--custom-model` can be repeated; update requires at least one update option. Add does not accept kind or base URL. API key configuration names an environment variable, not the secret itself. Examples: `noko provider list --output json`, `noko provider refresh`. See `noko model --skill`.

## Configuration and exit status

Operational commands use `~/.config/noko/config.toml` (or `$XDG_CONFIG_HOME/noko/config.toml`) and may access configured storage or services. Invalid configuration fails admission with exit 2. `noko provider --skill` and recognized nested `--skill` requests print this skill without config admission or runtime side effects. Exit 0 means success, 2 means invalid usage or configuration, and 1 generally means an operational failure; command or child execution can return a more specific status. See `noko --skill` for global conventions.
