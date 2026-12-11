# noko-google-analytics-reader

Tier-isolated Google Analytics CLI and plugin tools.

**Tier:** reader.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

The shared Google credential resolver supports `NOKO_GOOGLE_ANALYTICS_ACCESS_TOKEN`, `NOKO_GOOGLE_ANALYTICS_TOKEN_STORE_JSON`, `NOKO_GOOGLE_ANALYTICS_TOKEN_STORE_PATH`, `NOKO_GOOGLE_ANALYTICS_SERVICE_ACCOUNT_JSON`, `NOKO_GOOGLE_ANALYTICS_SERVICE_ACCOUNT_PATH`, `NOKO_GOOGLE_ANALYTICS_OAUTH_CLIENT_JSON`, `NOKO_GOOGLE_ANALYTICS_OAUTH_CLIENT_PATH`. Supply the credential source appropriate to the operation under `kinko exec`. A named profile uses the same suffixes with `NOKO_GOOGLE_ANALYTICS_CREDENTIAL_<PROFILE>_` instead; uppercase the profile and replace hyphens with underscores. Profile-specific values take precedence when configured. OAuth client JSON and path are alternatives; select the credential source required by your setup.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-google-analytics-reader
```

```text
Usage: graphql query <document> | query-file <path> | schema
```

The parser supports `graphql query` with `--variables`, `graphql query-file` with `--variables-file`, and `graphql schema`. The help switch is handled before these commands, so these calls display the same help rather than operation-specific descriptions.

```sh
noko-google-analytics-reader graphql query
```

```sh
noko-google-analytics-reader graphql query-file
```

```sh
noko-google-analytics-reader graphql schema
```

## Plugin command

The plugin manifest declares `noko plugin exec google-analytics-reader` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
