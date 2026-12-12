---
name: noko-auth
description: Manage web authentication users and credentials.
---

# noko auth

## Usage

- `noko auth invite <name>`
- `noko auth users [--output text|json]`
- `noko auth revoke-user <name>`
- `noko auth revoke-key <credential-id>`

Set `NOKO_WEB_ORIGIN` for authentication operations; `paths.web_auth_root` in `config.toml` selects the credential store. The default user listing is a JSON array; explicit JSON output wraps the list as `users`.

Example: `noko auth users --output json`.

## Exit codes

`0` success; `1` credential operation failure; `2` invalid arguments, missing origin, or invalid configuration.

Use `noko auth --skill` or a standalone nested command followed by `--skill` for this document; it bypasses configuration admission and has no runtime side effects. Normal operations use the configured paths and reject invalid configuration with exit 2. See `noko config --skill`.
