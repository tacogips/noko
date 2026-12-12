---
name: noko-setup
description: Inspect or initiate container runtime setup.
---

# noko setup

## Usage

`noko setup container [--dry-run | --print-script | --yes | --open-installer] [--output text|json]`. These action flags are mutually exclusive. `--open-installer` opens the platform installer; `--yes` fails when no pinned installation steps are available.

Example: `noko setup container --dry-run`.

## Exit codes

`0` success; `1` runtime failure; `2` invalid arguments or configuration. See `noko sandbox --skill` for container configuration.

Use `noko setup --skill` or a standalone nested command followed by `--skill` for this document; it bypasses configuration admission and has no runtime side effects. Normal operations use the configured paths and reject invalid configuration with exit 2. See `noko config --skill`.
