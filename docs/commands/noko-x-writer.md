# noko-x-writer

Tier-isolated X read and write CLI and plugin tools.

**Tier:** writer.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

NOKO-prefixed variables referenced by this binary or its integration family include: `NOKO_PLUGIN_ALLOWED_READ_ROOTS`, `NOKO_PLUGIN_STATE_DIR`, `NOKO_X_API_BASE_URL`, `NOKO_X_DIGEST_ACCOUNT_USERNAME`, `NOKO_X_DIGEST_LOOKBACK_MINUTES`. Availability depends on the operation.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The executable currently rejects the top-level help request below. Its response is shown for diagnosis; the available subcommands and flags cannot be established from live help until that product issue is fixed.

```sh
noko-x-writer
```

```text
{"error":{"code":"VALIDATION_ERROR"},"ok":false}
```

Source-listed options include `--json`, `--pretty`, `--token`, `--timeout-ms`, `--retry`, `--trace-id`, `--retry-backoff`, `--retry-base-ms`, `--retry-max-ms`, and `--media-root-dir`. The latter options require values. This executable does not offer top-level help.

## Plugin command

The plugin manifest declares `noko plugin exec x-writer` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.

X exit statuses: `2` validation; `3` missing authentication; `4` invalid, expired, or revoked authentication; `5` permission denied; `6` missing resource; `7` conflict; `8` rate limit; `9` upstream or network failure; `10` unsupported operation or internal error.

The X error categories map to statuses: `2` validation, `3` missing authentication, `4` invalid, expired or revoked authentication, `5` permission denied, `6` not found, `7` conflict, `8` rate limit, `9` upstream or network failure, and `10` unsupported or internal error.
