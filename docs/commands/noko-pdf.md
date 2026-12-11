# noko-pdf

Tier-isolated PDF inspection and manipulation CLI and plugin tools.

**Tier:** full.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

NOKO-prefixed variables referenced by this binary or its integration family include: `NOKO_PLUGIN_ID`. Availability depends on the operation.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-pdf
```

```text
Usage: noko-pdf [GLOBAL OPTIONS] <OPERATION> [OPTIONS] <INPUT>

Read operations: info, outline, text, pages, attachments, images, extract-attachments, extract-images, validate, workflow-read

Global options: --help, --version, --pretty, --repair, --password-file FILE, --password-stdin, --max-input-bytes N, --max-objects N, --max-pages N, --max-stream-bytes N, --max-decompressed-bytes N, --max-output-bytes N, --max-text-bytes N, --max-extracted-files N, --timeout-ms N

Write operations: merge, split, extract-pages, delete-pages, reorder, rotate, set-metadata, clear-metadata, optimize, encrypt, decrypt, workflow-write
Write options: --output FILE, --output-dir DIR, --force, --in-place
```

## Plugin command

The plugin manifest declares `noko plugin exec pdf` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.


PDF-specific statuses: `3` policy, tier or output denial; `4` invalid or unsupported PDF; `5` limit or timeout; `6` password error; `7` I/O error; `8` internal or worker failure.