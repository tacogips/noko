# noko-instagram-writer

Tier-isolated Instagram CLI and plugin tools.

**Tier:** writer.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

NOKO-prefixed variables referenced by this binary or its integration family include: `NOKO_INSTAGRAM_CONFIG`. Availability depends on the operation.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-instagram-writer
```

```text
Usage: noko-instagram-writer <command> [options]
  subscriptions subscribe --account <id> --field <name>... --yes
  subscriptions delete --account <id> --yes
```

## Plugin command

The plugin manifest declares `noko plugin exec instagram-writer` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.

Instagram uses status `3` for configuration errors and `5` for input, preflight, or decoding errors.
