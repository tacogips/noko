# noko-tiktok-business-reader

Tier-isolated TikTok Business CLI and plugin tools.

**Tier:** reader.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

NOKO-prefixed variables referenced by this binary or its integration family include: `NOKO_TIKTOK_BUSINESS_CONFIG`. Availability depends on the operation.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The executable currently rejects the top-level help request below. Its response is shown for diagnosis; the available subcommands and flags cannot be established from live help until that product issue is fixed.

```sh
noko-tiktok-business-reader
```

```text
invalid argument: unknown read operation
```

Source-listed operations: `catalog show`, `config validate`, `advertisers.list`, `advertisers.get`, `campaigns.list`, `adgroups.list`, `ads.list`, and `reports.integrated`. Read options are `--config`, `--profile`, `--request`, `--request-file`, `--advertiser-id`, `--ids`, `--page`, and `--page-size`, each with a value. The selected profile names the environment variable containing the access token; supply it through `kinko exec`.

## Plugin command

The plugin manifest declares `noko plugin exec tiktok-business-reader` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
