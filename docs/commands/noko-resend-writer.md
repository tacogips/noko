# noko-resend-writer

Tier-isolated Resend email CLI and plugin tools.

**Tier:** writer.

## Credentials and environment

Supply any service credentials required by the selected operation through `kinko exec`; do not put secret values in command arguments or committed files.

Supply `RESEND_API_KEY` under `kinko exec` for authenticated operations; the credential resolver also supports a configured alternative environment-variable name.

For host-injected plugin variables and their meanings, see [Environment Variables](../../design-docs/specs/command.md#6-environment-variables). Plugin host tokens are short-lived and supplied by the host.

## Commands and options

The following is the live top-level help for this executable. The invocation below requests help when `--help` is appended.

```sh
noko-resend-writer
```

```text
Resend commands:
emails get
emails list
emails attachments list
emails attachments get
receiving get
receiving list
receiving attachments list
receiving attachments get
domains get
domains list
domains claim get
api-keys list
segments get
segments list
audiences get
audiences list
contacts get
contacts list
contacts topics list
contacts segments list
contact-properties get
contact-properties list
contacts imports get
contacts imports list
broadcasts get
broadcasts list
templates get
templates list
topics get
topics list
webhooks get
webhooks list
automations get
automations list
automations runs list
automations runs get
events get
events list
logs get
logs list
oauth-grants list
suppressions get
suppressions list
emails send
emails batch
emails update
emails cancel
domains create
domains update
domains verify
domains remove
domains claim create
domains claim verify
api-keys create
api-keys remove
segments create
segments remove
audiences create
audiences remove
contacts create
contacts update
contacts remove
contacts topics update
contacts segments add
contacts segments remove
contact-properties create
contact-properties update
contact-properties remove
contacts imports create
broadcasts create
broadcasts update
broadcasts send
broadcasts cancel
broadcasts remove
templates create
templates update
templates publish
templates duplicate
templates remove
topics create
topics update
topics remove
webhooks create
webhooks update
webhooks remove
events create
events update
events remove
events send
automations create
automations update
automations stop
automations remove
oauth-grants revoke
suppressions add
suppressions remove
suppressions batch add
suppressions batch remove
```

## Plugin command

The plugin manifest declares `noko plugin exec resend-writer` for this executable. Plugin execution dispatches the same command through the installed plugin; use the applicable arguments shown in its help.

## Exit status

Exit status `0` indicates success, including help. The standalone convention assigns `2` to usage errors; other nonzero statuses are domain-specific failures. See [standalone exit codes](../../design-docs/specs/command.md#32-standalone-plugin--tool-binary-exit-codes) and the integration source for operation-specific statuses.
