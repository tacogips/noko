# Remote chat inputs on Darwin

`noko events serve --help` lists the four remote chat readers. They require
`--source-grants --remote-sources --runtime-environment-channel stdin` and a
version 2 source grant. Choose a private local owner root `BASE` and use the
existing event configuration resolver to select `BASE/events`. The default is
`$HOME/.noko/nokoapp/events`. Keep the directories private and the configuration
and grant files owned by the serving user, with mode 0600.

Register an active workflow in the local catalog visible to serve. This
example only runs a local literal step.

```sh
noko workflow register - <<'JSON'
{"format":"noko-local-v1","id":"chat-inbox","entryStepId":"log","nodes":[{"id":"local","kind":"literal","text":"New chat event"}],"steps":[{"id":"log","nodeId":"local"}],"transitions":[]}
JSON
```

Write `BASE/events/events.json` with the sources and the rules that may consume
them. Use the exact API base URL and identifiers for each account. The account
labels in the grant are local operator-chosen identifiers. The Telegram bot
must have a single update consumer across installations because advancing its
offset acknowledges updates for the whole bot.

```json
{
  "sources": [
    {"id":"tg","kind":"telegram","base_url":"https://api.telegram.org","token_env":"TG_EVENT_TOKEN","cursor_path":"tg.cursor"},
    {"id":"dc","kind":"discord","base_url":"https://discord.com/api/v10","token_env":"DC_EVENT_TOKEN","channel":"123456789","cursor_path":"dc.cursor"},
    {"id":"sl","kind":"slack","base_url":"https://slack.com/api","token_env":"SL_EVENT_TOKEN","channel":"C123456789","cursor_path":"sl.cursor"},
    {"id":"mx","kind":"matrix","base_url":"https://matrix.example.org","token_env":"MX_EVENT_TOKEN","cursor_path":"mx.cursor"}
  ],
  "rules": [
    {"id":"tg-inbox","source":"tg","workflow":"chat-inbox","input_template":{}},
    {"id":"dc-inbox","source":"dc","workflow":"chat-inbox","input_template":{}},
    {"id":"sl-inbox","source":"sl","workflow":"chat-inbox","input_template":{}},
    {"id":"mx-inbox","source":"mx","workflow":"chat-inbox","input_template":{}}
  ]
}
```

Write `BASE/events/source-grants.json` beside it. Replace each `EVENTS_SHA256`
with the lowercase digest from `shasum -a 256 "$BASE/events/events.json"`.
Discord and Slack each grant the configured channel. Telegram and Matrix
grant access to the account feed, then filter to the exact listed chat IDs
or joined room IDs before routing observations to rules.

```json
{
  "version": 2,
  "grants": [
    {"source_id":"tg","adapter":"telegram","config_sha256":"EVENTS_SHA256","account":"bot-inbox","endpoint":"https://api.telegram.org","operation":"getUpdates","channels":["-123456789"]},
    {"source_id":"dc","adapter":"discord","config_sha256":"EVENTS_SHA256","account":"discord-inbox","endpoint":"https://discord.com/api/v10","operation":"channel.messages","channels":["123456789"]},
    {"source_id":"sl","adapter":"slack","config_sha256":"EVENTS_SHA256","account":"slack-inbox","endpoint":"https://slack.com/api","operation":"conversations.history","channels":["C123456789"]},
    {"source_id":"mx","adapter":"matrix","config_sha256":"EVENTS_SHA256","account":"matrix-inbox","endpoint":"https://matrix.example.org","operation":"sync","channels":["!inbox:matrix.example.org"]}
  ]
}
```

Use a private control stream to supply the credentials. The first frame is
one newline-terminated JSON object with a positive generation and all named
credentials. The following redacted example shows the shape. Supply the
actual credentials through the stream and keep them out of command
arguments, configuration, shell history, and workflow inputs.

```json
{"generation":1,"values":{"TG_EVENT_TOKEN":"123456789:REDACTED","DC_EVENT_TOKEN":"REDACTED","SL_EVENT_TOKEN":"REDACTED","MX_EVENT_TOKEN":"REDACTED"}}
```

```sh
noko events serve --source-grants --remote-sources --runtime-environment-channel stdin < "$PRIVATE_CONTROL_STREAM"
noko events list --local-root "$BASE" --output json
```

Each reader first establishes a silent baseline. Only later observations
from granted channels reach rules. A restart with the same binding and
credentials resumes the durable position, including any pending work.
Provider retention and gaps can limit what is recoverable. A limited
Matrix timeline after baseline suspends advancement. If Telegram startup
stops after requesting a baseline but before persisting it, serve refuses
to repeat the destructive baseline automatically.

The durable cursor advances after the corresponding receipts and source
witnesses settle. Stop the owner before rotating the receipt log and retain
the log archive, source state and seen index together. Replacing a grant or
configuration or sending a later frame that names a credential suspends the
affected admission. A later frame with a higher generation can revoke a
credential by setting its value to null. Start a new admitted serve to
resume. A restart with a changed principal or credential may be refused
against the saved binding. Use a distinct source ID for a changed physical
binding and account for the resulting new baseline.

`--dry-run` and `--read-only` preview the source descriptors without opening
remote readers. Recorded sources still use their separate offline grant.
Reading chat inputs grants intake only. Replies use `--chat-replies` and
separate exact authorization. A dispatched event receipt records workflow
dispatch and gives no delivery assurance for a reply.
