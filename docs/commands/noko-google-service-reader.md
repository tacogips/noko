# noko-google-service-reader

Tier-isolated Google Cloud and Workspace CLI and plugin tools.

**Tier:** reader.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

The shared Google credential resolver supports `NOKO_GOOGLE_SERVICE_ACCESS_TOKEN`, `NOKO_GOOGLE_SERVICE_TOKEN_STORE_JSON`, `NOKO_GOOGLE_SERVICE_TOKEN_STORE_PATH`, `NOKO_GOOGLE_SERVICE_SERVICE_ACCOUNT_JSON`, `NOKO_GOOGLE_SERVICE_SERVICE_ACCOUNT_PATH`, `NOKO_GOOGLE_SERVICE_OAUTH_CLIENT_JSON`, `NOKO_GOOGLE_SERVICE_OAUTH_CLIENT_PATH`. Supply the credential source appropriate to the operation under `kinko exec`. A named profile uses the same suffixes with `NOKO_GOOGLE_SERVICE_CREDENTIAL_<PROFILE>_` instead; uppercase the profile and replace hyphens with underscores. Profile-specific values take precedence when configured. OAuth client JSON and path are alternatives; select the credential source required by your setup.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-google-service-reader
```

```text
noko-google-service-reader: Google Service commands
```

Source-listed operations for this tier: `services list|get`, `operations get`, `iam permissions test`, `api-keys list|get`, `billing accounts list|get`, `billing projects get`, and `quotas limits|usage|overrides list`. The parser recognizes valued `--name value` or `--name=value` options and the valueless `--no-browser`; individual operations constrain which names are accepted. Subcommand help is unavailable: the parser recognizes `--help` only as the sole argument.

## Plugin command

The plugin manifest declares `noko plugin exec google-service-reader` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
