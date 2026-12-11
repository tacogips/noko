# noko-x-reader

Tier-isolated X read and write CLI and plugin tools.

**Tier:** reader.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

NOKO-prefixed variables referenced by this binary or its integration family include: `NOKO_ARTIFACT_DIR`, `NOKO_PLUGIN_ID`, `NOKO_PLUGIN_STATE_DIR`, `NOKO_WORKFLOW_WORKING_DIR`, `NOKO_X_DIGEST_ACCOUNT_USERNAME`, `NOKO_X_DIGEST_LOOKBACK_MINUTES`, `NOKO_X_DIGEST_MAX_POSTS`, `NOKO_X_DIGEST_STATE_FILE`. Availability depends on the operation.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-x-reader
```

```text
Usage: noko-x-reader <COMMAND>

Commands:
  graphql query    Execute a GraphQL read
  sdk-query        Execute an SDK query from standard input
  collect          Collect results from standard input
  digest           Process a digest from standard input
  stream           Stream sampled or filtered posts
  capabilities list  List available commands
  health           Show health
  version          Show version
```

## Plugin command

The plugin manifest declares `noko plugin exec x-reader` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.

X exit statuses: `2` validation; `3` missing authentication; `4` invalid, expired, or revoked authentication; `5` permission denied; `6` missing resource; `7` conflict; `8` rate limit; `9` upstream or network failure; `10` unsupported operation or internal error.

The X error categories map to statuses: `2` validation, `3` missing authentication, `4` invalid, expired or revoked authentication, `5` permission denied, `6` not found, `7` conflict, `8` rate limit, `9` upstream or network failure, and `10` unsupported or internal error.
