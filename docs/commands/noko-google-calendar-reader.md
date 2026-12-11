# noko-google-calendar-reader

Tier-isolated Google Calendar CLI and plugin tools.

**Tier:** reader.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

The shared Google credential resolver supports `NOKO_GOOGLE_CALENDAR_ACCESS_TOKEN`, `NOKO_GOOGLE_CALENDAR_TOKEN_STORE_JSON`, `NOKO_GOOGLE_CALENDAR_TOKEN_STORE_PATH`, `NOKO_GOOGLE_CALENDAR_SERVICE_ACCOUNT_JSON`, `NOKO_GOOGLE_CALENDAR_SERVICE_ACCOUNT_PATH`, `NOKO_GOOGLE_CALENDAR_OAUTH_CLIENT_JSON`, `NOKO_GOOGLE_CALENDAR_OAUTH_CLIENT_PATH`. Supply the credential source appropriate to the operation under `kinko exec`. A named profile uses the same suffixes with `NOKO_GOOGLE_CALENDAR_CREDENTIAL_<PROFILE>_` instead; uppercase the profile and replace hyphens with underscores. Profile-specific values take precedence when configured. OAuth client JSON and path are alternatives; select the credential source required by your setup.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-google-calendar-reader
```

```text
Google Calendar
Usage: auth login|status|refresh|logout | free-busy JSON | raw-api METHOD PATH ACCESS [JSON] | graphql QUERY [JSON] | calendars | events CALENDAR | event CALENDAR ID | create CALENDAR JSON | update CALENDAR ID JSON | delete CALENDAR ID
GraphQL inline arguments are rejected; supply arguments as JSON. Selection sets do not filter the response.
NOKO_GOOGLE_CALENDAR_API_BASE_URL overrides the Calendar API base URL.
```

## Plugin command

The plugin manifest declares `noko plugin exec google-calendar-reader` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
