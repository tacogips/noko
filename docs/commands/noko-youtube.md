# noko-youtube

Tier-isolated YouTube data and transcript CLI and plugin tools.

**Tier:** full.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

The shared Google credential resolver supports `NOKO_YOUTUBE_ACCESS_TOKEN`, `NOKO_YOUTUBE_TOKEN_STORE_JSON`, `NOKO_YOUTUBE_TOKEN_STORE_PATH`, `NOKO_YOUTUBE_SERVICE_ACCOUNT_JSON`, `NOKO_YOUTUBE_SERVICE_ACCOUNT_PATH`, `NOKO_YOUTUBE_OAUTH_CLIENT_JSON`, `NOKO_YOUTUBE_OAUTH_CLIENT_PATH`. Supply the credential source appropriate to the operation under `kinko exec`. A named profile uses the same suffixes with `NOKO_YOUTUBE_CREDENTIAL_<PROFILE>_` instead; uppercase the profile and replace hyphens with underscores. Profile-specific values take precedence when configured. OAuth client JSON and path are alternatives; select the credential source required by your setup.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-youtube
```

```text
Usage: noko-youtube <list|videos|channels|playlist-items|captions|collect|video-upload|video-privacy|caption-upload|insert|delete|auth>

Write commands resolve tokens from direct input or saved credentials, refreshing when needed, and require an explicit --scope force-ssl declaration:
  insert --scope force-ssl --expected-channel ID --channel-id ID
  delete --scope force-ssl --expected-channel ID --subscription-id ID
  video-privacy --scope force-ssl --expected-channel ID --video-id ID --privacy private|public|unlisted
  caption-upload --scope force-ssl --expected-channel ID --video-id ID --name NAME --language CODE --media-type TYPE --file PATH
  video-upload --scope force-ssl --expected-channel ID --title TITLE --media-type TYPE --file PATH [--description TEXT]
```

## Plugin command

The plugin manifest declares `noko plugin exec youtube` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
