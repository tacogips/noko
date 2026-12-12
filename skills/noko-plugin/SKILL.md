---
name: noko-plugin
description: Manage and run installed plugins.
---

# noko plugin

Manage plugin discovery, installation, trust, configuration, and execution.

```text
noko plugin <operation> [arguments] [--scope user|project] [--working-dir DIR]
noko plugin exec <command> [options] [-- <child arguments...>]
noko plugin exec --list [options]
```

Operations: `search [query] [--output text|json]`, `download`, `install`, `uninstall`, `update`, `link`, `unlink`, `trust`, `enable`, `disable`, `list [--output text|json]`, `config-dir <id>`, `config`, `action`, `exec`, and `log <id>`. `--scope` and `--working-dir` follow the operation. `exec` resolves a manifest command name and supports `--list`, `--offline`, `--sandbox auto`, and `--grant-cwd read|write` (the cwd grant is for command execution). Install or link accepts `--trust write|emit` and `--yes`; `trust <id> --tier read|write|emit [--yes]` changes trust. `config` supports `show`, `deny`, `allow`, `set-auto-install`, `set-sandbox`, and `set-egress`; `config set-sandbox <true|false> [--release ID]` controls sandboxing. Consult `noko plugin <operation> --help` for operation-specific arguments and sandbox settings. Plugin execution passes arguments after `--` to the child; child exit status may be propagated.

Examples: `noko plugin list --output json`, `noko plugin exec reader -- --help`.

## Configuration and exit status

Operational commands use `~/.config/noko/config.toml` (or `$XDG_CONFIG_HOME/noko/config.toml`) and may access configured storage or services. Invalid configuration fails admission with exit 2. `noko plugin --skill` and recognized nested `--skill` requests print this skill without config admission or runtime side effects. Exit 0 means success, 2 means invalid usage or configuration, and 1 generally means an operational failure; command or child execution can return a more specific status. See `noko --skill` for global conventions.
