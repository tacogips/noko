# noko-meta-marketing-writer

Tier-isolated Meta Marketing CLI, spend-safe broker, and plugin tools.

**Tier:** writer.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

Supply `META_ACCESS_TOKEN` under `kinko exec` for authenticated operations; the writer reads it for brokered plan application, while offline plan creation does not require it.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The executable currently rejects the top-level help request below. Its response is shown for diagnosis; the available subcommands and flags cannot be established from live help until that product issue is fixed.

```sh
noko-meta-marketing-writer
```

```text
{"ok":false,"error":"invalidArgument"}
```

Source-listed commands include `graph post`, `plan apply`, and `plan reconcile`. The `graph post` plan creation options are `--account`, `--path`, `--body`, and `--plan-out`, each with a value. Direct application through `graph post --apply true` is denied.

## Plugin command

The plugin manifest declares `noko plugin exec meta-marketing-writer` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
