# noko-google-document-ocr-deleter

Tier-isolated Google Document OCR CLI and plugin tools.

**Tier:** deleter.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

The shared Google credential resolver supports `NOKO_GOOGLE_DOCUMENT_OCR_ACCESS_TOKEN`, `NOKO_GOOGLE_DOCUMENT_OCR_TOKEN_STORE_JSON`, `NOKO_GOOGLE_DOCUMENT_OCR_TOKEN_STORE_PATH`, `NOKO_GOOGLE_DOCUMENT_OCR_SERVICE_ACCOUNT_JSON`, `NOKO_GOOGLE_DOCUMENT_OCR_SERVICE_ACCOUNT_PATH`, `NOKO_GOOGLE_DOCUMENT_OCR_OAUTH_CLIENT_JSON`, `NOKO_GOOGLE_DOCUMENT_OCR_OAUTH_CLIENT_PATH`. Supply the credential source appropriate to the operation under `kinko exec`. A named profile uses the same suffixes with `NOKO_GOOGLE_DOCUMENT_OCR_CREDENTIAL_<PROFILE>_` instead; uppercase the profile and replace hyphens with underscores. Profile-specific values take precedence when configured. OAuth client JSON and path are alternatives; select the credential source required by your setup.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-google-document-ocr-deleter
```

```text
Usage: noko-google-document-ocr-deleter methods | discovery | auth login|logout|status|revoke | reader|writer|deleter METHOD
```

The command parser also accepts `methods` and `discovery` with optional `--api-version v1|v1beta3`; `discovery` also accepts a positional version. `auth` accepts `login`, `logout`, `status`, or `revoke`. Tier calls use `reader`, `writer`, or `deleter` followed by a method; available tiers depend on the executable. The parser does not implement operation-specific help.

## Plugin command

The plugin manifest declares `noko plugin exec google-document-ocr-deleter` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
