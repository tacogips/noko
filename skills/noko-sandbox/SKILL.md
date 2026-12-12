---
name: noko-sandbox
description: Manage container profiles and run sandboxed processes.
---

# noko sandbox

## Usage

- `noko sandbox container list [--output text|json]`
- `noko sandbox container register <name> --runtime <runtime> --image <image> [--runner-path <absolute-path>] [--replace]`
- `noko sandbox container remove <name> [--force]`
- `noko sandbox container default <name>` or `default --clear` or `default --runtime <runtime> --image <image> [--runner-path <absolute-path>]`
- `noko sandbox container show [name] [--default] [--resolve] [--output text|json]` (a name and `--default` cannot be combined).
- `noko sandbox run [--backend auto|seatbelt|bubblewrap|container] [--working-dir PATH] [--read-path PATH]... [--write-path PATH]... [--credential-path PATH]... [--env NAME]... [--allow-network] [--timeout-ms N] [--container-image IMAGE] [--options TEXT] -- <executable> [arguments...]`

The `--` separator is required for the executable and its arguments. Network is denied unless allowed; the default timeout is 120000 ms. Container backend and image execution are currently unavailable. Defaults may also be configured under `sandbox.default_container` in `config.toml`.

Example: `noko sandbox container list --output json`.

## Exit codes

`0` success; `1` operational failure; `2` invalid arguments or configuration; `125` sandbox setup, backend, or container guard failure, including failed `show --resolve`. A sandboxed child can return its own exit code. See `noko setup --skill`.

Use `noko sandbox --skill` or a standalone nested command followed by `--skill` for this document; it bypasses configuration admission and has no runtime side effects. Normal operations use the configured paths and reject invalid configuration with exit 2. See `noko config --skill`.
