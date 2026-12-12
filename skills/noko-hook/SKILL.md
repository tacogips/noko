---
name: noko-hook
description: Capture hook input from supported agent clients.
---

# noko hook

```text
noko hook <codex|claude|cursor|gemini> [--dry-run | FILE]
```

Reads standard input when no file is specified. `--dry-run` selects a sample input and cannot be combined with a file. Capture output and errors describe the result. Examples: `noko hook codex --dry-run`, `noko hook gemini payload.json`.

## Configuration and exit status

Operational commands use `~/.config/noko/config.toml` (or `$XDG_CONFIG_HOME/noko/config.toml`) and may access configured storage or services. Invalid configuration fails admission with exit 2. `noko hook --skill` and recognized nested `--skill` requests print this skill without config admission or runtime side effects. Exit 0 means success, 2 means invalid usage or configuration, and 1 generally means an operational failure; command or child execution can return a more specific status. See `noko --skill` for global conventions.
