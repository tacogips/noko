---
name: noko-instance
description: Manage and execute configured workflow instances.
---

# noko instance

```text
noko instance list [options]
noko instance {show|create|update|remove|reload|run|executions|cancel} ID [options]
```

Create requires `--workflow`. Options include `--workflow`, `--scope`, `--instance-scope`, `--variables`, `--node-patch`, repeated `--env`, `--env-file`, `--display-name`, `--working-dir`, `--cwd`, `--profile`, `--server`, `--auth-token-file`, `--output`, `--reason`, `--interrupt-running`, `--wait-idle`, `--timeout-seconds`, `--wait`, `--poll-interval-seconds`, `--allow-overlap`, `--limit`, and `--session`. Variables and node patches are JSON objects. Scopes are `project`, `user`, or `all`; mutations create/update/remove reject `all`. `--allow-overlap` is restricted to run. `--server URL` selects a service endpoint. A waited run can propagate the execution status.

Examples: `noko instance list --output json`, `noko instance create demo --workflow example`. See `noko environment --skill`.

## Configuration and exit status

Operational commands use `~/.config/noko/config.toml` (or `$XDG_CONFIG_HOME/noko/config.toml`) and may access configured storage or services. Invalid configuration fails admission with exit 2. `noko instance --skill` and recognized nested `--skill` requests print this skill without config admission or runtime side effects. Exit 0 means success, 2 means invalid usage or configuration, and 1 generally means an operational failure; command or child execution can return a more specific status. See `noko --skill` for global conventions.
