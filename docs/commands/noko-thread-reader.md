# noko-thread-reader

Tier-isolated Threads CLI and plugin tools.

**Tier:** reader.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

NOKO-prefixed variables referenced by this binary or its integration family include: `NOKO_THREADS_ACCESS_TOKEN`. Availability depends on the operation.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-thread-reader
```

```text
noko-thread-reader
Commands: scopes, auth-url, intent-post, intent-follow, webhook-verify, webhook-parse, me, posts, post, replies, conversation, mentions, insights, user-insights, publishing-limit, container-status, keyword-search, location-search, location, oembed, profile-lookup, profile-posts, pending-replies, ghost-posts, reposts, token-debug
```

## Plugin command

The plugin manifest declares `noko plugin exec thread-reader` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
