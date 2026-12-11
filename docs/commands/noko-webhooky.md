# noko-webhooky

Webhook ingress and relay CLI and event plugin tool.

**Tier:** full.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

NOKO-prefixed variables referenced by this binary or its integration family include: `NOKO_PLUGIN_ID`, `NOKO_PLUGIN_STATE_DIR`. Availability depends on the operation.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-webhooky
```

```text
Usage: noko-webhooky <stream|verify|dedupe-key> [options]
stream --fetch-uuid ID [--no-reconnect] [--query-credentials] [--max-records N]
verify --source-id ID --profile svix-v1|timestamp-body-v1 --timestamp SECONDS --signature BASE64 [--delivery-id ID] [--replay-store PATH|--no-replay-check]
dedupe-key --source-id ID --timestamp SECONDS --payload JSON
```

## Plugin command

The plugin manifest declares `noko plugin exec webhooky` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
