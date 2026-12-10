# noko-meta-marketing-deleter

Tier-isolated Meta Marketing CLI, spend-safe broker, and plugin tools.

**Tier:** deleter.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

Supply `META_ACCESS_TOKEN` under `kinko exec` for authenticated operations; the writer reads it for brokered plan application, while offline plan creation does not require it.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-meta-marketing-deleter
```

```text
{"ok":true,"usage":"graph delete --api-version VERSION --path PATH --confirm-path PATH"}
```

## Plugin command

The plugin manifest declares `noko plugin exec meta-marketing-deleter` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
