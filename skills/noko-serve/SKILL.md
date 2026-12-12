---
name: noko-serve
description: Run the local service host or probe it.
---

# noko serve

Start the service host or perform a one-shot probe.

```text
noko serve [--profile NAME] [--host HOST] [--port PORT] [--server-name NAME] [--web-root DIR] [--working-dir DIR] [--monitor-poll-ms N] [--monitor-reattach-backoff-ms N] [--monitor-ownership-retry-ms N]
noko serve {status|health|overview|graphql}
```

Examples: `noko serve --host 127.0.0.1 --port 8787`, `noko serve health`. See `noko tui --skill` for terminal access.

## Configuration and exit status

Operational commands use `~/.config/noko/config.toml` (or `$XDG_CONFIG_HOME/noko/config.toml`) and may access configured storage or services. Invalid configuration fails admission with exit 2. `noko serve --skill` and recognized nested `--skill` requests print this skill without config admission or runtime side effects. Exit 0 means success, 2 means invalid usage or configuration, and 1 generally means an operational failure; command or child execution can return a more specific status. See `noko --skill` for global conventions.
