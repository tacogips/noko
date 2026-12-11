# noko-meta-marketing-trusted-head-broker

Tier-isolated Meta Marketing CLI, spend-safe broker, and plugin tools.

**Tier:** broker.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

The broker configures its local state directory, socket and writer UID; it does not itself resolve an access token. The writer resolves `META_ACCESS_TOKEN` under `kinko exec` when applying a brokered plan.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The executable currently rejects the top-level help request below. Its response is shown for diagnosis; the available subcommands and flags cannot be established from live help until that product issue is fixed.

```sh
noko-meta-marketing-trusted-head-broker
```

```text
{"ok":false,"error":"broker configuration or request denied"}
```

The broker accepts `--state-dir`, `--socket`, and `--writer-uid`, each with a value. It requires a valid local broker configuration and does not offer a standalone help command.

## Plugin command

The catalog does not associate this executable with a plugin manifest declaring a `[[commands]]` entry for it.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
