---
name: noko-config
description: Inspect and manage the private configuration file.
---

# noko config

The file is `$XDG_CONFIG_HOME/noko/config.toml`, or `$HOME/.config/noko/config.toml` when XDG_CONFIG_HOME is unset. Writes use private `0600` permissions.

## Usage

- `noko config path [--output text|json]` resolves the location.
- `noko config show [--effective] [--output toml|json]` shows persisted or effective configuration.
- `noko config init [--force] [--output text|json]` creates defaults; force can replace an invalid regular file.
- `noko config validate [--output text|json]` checks permissions and schema.
- `noko config set <key> <value> [--output text|json]` updates one allowlisted key.

Allowed keys: `paths.database`, `paths.artifact_root`, `paths.event_root`, `paths.web_auth_root`, `plugin.catalog.url`, `tools.git_executable`, `tools.voice_helper_path`, `sandbox.default_container.profile`, `sandbox.default_container.runtime`, and `sandbox.default_container.image`. An empty value clears an optional plugin, tool, or sandbox override.

Example: `noko config set paths.database /absolute/path/noko.sqlite`.

## Exit codes

`0` is success. `2` indicates usage, invalid set values, or Stage A location errors. Config commands bypass Stage B runtime admission: `path` can report the location of an invalid file, while `show`, `validate`, `init`, and `set` return `1` for invalid configuration or other configuration operation failures. Use `validate` and, when appropriate, `init --force` to repair it. `noko config --skill` bypasses both stages without side effects.
