# noko-apple

Standalone macOS Apple Calendar, Reminders, Notes, Mail, and Notification CLI tools.

**Tier:** standalone.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

NOKO-prefixed variables referenced by this binary or its integration family include: `NOKO_APPLE_CACHE_DIR`, `NOKO_APPLE_CONFIG`. Availability depends on the operation.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-apple
```

```text
Usage: noko-apple [--config PATH] [--pretty] <command>
Commands: version, config validate, permissions status, permissions request, file download, cache prune, graphql, schema print, schema search
```

## Plugin command

The catalog does not associate this executable with a plugin manifest declaring a `[[commands]]` entry for it.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
