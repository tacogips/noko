---
name: noko-tui
description: Open the terminal workspace locally or connect to a service.
---

# noko tui

Open an embedded service host or attach to an existing host.

```text
noko tui [--socket PATH | --connect URL --auth-token-file PATH]
```

`--connect` requires `--auth-token-file`; the token file requires `--connect`. Socket and connect modes are mutually exclusive. Example: `noko tui --socket /tmp/noko.sock`. See `noko serve --skill`.

## Configuration and exit status

Operational commands use `~/.config/noko/config.toml` (or `$XDG_CONFIG_HOME/noko/config.toml`) and may access configured storage or services. Invalid configuration fails admission with exit 2. `noko tui --skill` and recognized nested `--skill` requests print this skill without config admission or runtime side effects. Exit 0 means success, 2 means invalid usage or configuration, and 1 generally means an operational failure; command or child execution can return a more specific status. See `noko --skill` for global conventions.
