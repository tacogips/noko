# noko-wrike-writer

Tier-isolated Wrike CLI and plugin tools.

**Tier:** writer.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

Supply the access token or OAuth client credentials through `kinko exec` using the integration’s configured credential environment mechanism. The currently implemented variable names use legacy terminology; see the product gap recorded in the slice findings.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-wrike-writer
```

```text
Wrike writer
Usage: graphql query|query-file|schema|search|operation; auth oauth2|status|logout
```

## Plugin command

The plugin manifest declares `noko plugin exec wrike-writer` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
