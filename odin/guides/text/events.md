# noko events

Receive, replay and serve events in a private event ledger. Local commands and
recorded sources work offline. Remote sources and chat replies require explicit
serve options and separate grants on builds that include those adapters.

## Commands

```text
noko events init --store ROOT --instance ID [--bind BINDING]...
noko events receive --store ROOT --instance ID --source ID --event ID --cursor N --file NAME
noko events replay --store ROOT --instance ID --source ID --event ID
noko events deliver --store ROOT --instance ID --source ID --event ID --cursor N --token TOKEN [--sink SINK --revision R]
noko events ack --store ROOT --instance ID --source ID --event ID --cursor N --token TOKEN [--sink SINK --revision R]
noko events reconcile --store ROOT --instance ID --source ID --event ID --cursor N --token TOKEN --sink SINK --revision R --action retry|quarantine
noko events occurrence --store ROOT --instance ID --routine ID --cursor N --at INSTANT --zone ZONE (--cron EXPR | --every N) --active N --queued N [OPTIONS]
noko events schedules list [--output json|jsonl|text|table]
noko events schedules inspect|cancel ID [--output json|jsonl|text|table]
noko events validate [--scope user|project|auto|all] [--output json|jsonl|text|table]
noko events emit SOURCE_ID --event-file PATH [--file PATH] [--dry-run|--read-only] [OPTIONS]
noko events emit SOURCE_ID --scope project|user --redispatch RECEIPT_ID --retry-key KEY [OPTIONS]
noko events serve [--limit N] [--dry-run|--read-only] [--source-grants [--remote-sources [--chat-replies]]] [OPTIONS]
noko events list --local-root BASE [OPTIONS]
noko events list --local-root BASE --receipt-id ID [--read-only] [--output json]
noko events replies --local-root BASE [OPTIONS]
```

## Examples

```sh
noko events init --store "$ROOT" --instance "$INSTANCE"
noko events validate --output json
```

## Offline sources

`events serve --source-grants` reads the private `source-grants.json` beside the resolved
`events.json`. Each grant names one configured source and includes the lowercase SHA-256
of the exact `events.json` bytes. A file-change source with id `watch` and path `incoming`
can use the following grant. Replace the digest with the output of
`shasum -a 256 "$ROOT/events.json"`.

```json
{
  "sources": [{"id":"watch","kind":"file-change","path":"incoming"}],
  "rules": [{"id":"inspect-change","source":"watch","workflow":"observe","input_template":{}}]
}
```

```json
{
  "version": 1,
  "grants": [{
    "source_id": "watch",
    "adapter": "file-change",
    "path": "incoming",
    "config_sha256": "REPLACE_WITH_EVENTS_JSON_DIGEST"
  }]
}
```

Create `incoming` inside the event root with mode 0700 and watch files with mode 0600.
The first scan establishes a silent baseline. Later scans report created, changed and
deleted relative paths. An identical replacement is silent.

Register the `observe` workflow in the selected local catalog. Save the
following definition as `observe.json`, then run
`noko workflow register observe.json` and `noko events serve --source-grants`.

```json
{"format":"noko-local-v1","id":"observe","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"Observed"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}
```

The recorded adapters are `telegram`, `discord`, `slack`, `matrix` and `webhooky`.
Replace the grant's `path` with an opaque local `account` and a `recording` path relative to
the private `recordings` directory. Chat and Matrix use JSONL poll pages with
`source_id`, `adapter`, `account`, the configured `channel` when present, `since`, and
`next`. Use JSON null for the initial `since`. Chat pages carry a `messages` array of
normalized messages. Matrix pages carry the sync object as `payload`. The first Matrix
sync establishes its cursor. Webhooky reads relay records with integer `t`, `payload`,
and optional boolean `fetched`. Each complete line ends with a line feed.

A source grant permits reading the specified local input and submitting observations to
its configured rules. Agent workflows still require the separate launch grant. One
writer per source retains its cursor and pending observations in `sources.v1`. Keep that
directory with `receipts.jsonl` during maintenance. Append to recordings without
rewriting their consumed bytes. If a possible local start lacks a receipt, keep the
pending state for reconciliation. A changed grant or configuration requires fresh
admission. Both read-only options keep source progress in memory.

## Remote sources

Use a private owner directory, called `BASE` here. The event root is
`BASE/events`. The default is `$HOME/.noko/nokoapp/events`. For a custom root
set `event_root` under `[paths]` in the Noko `config.toml` to the canonical
absolute path ending in `/events`. Keep the owner directory and event files
private (0700 for directories and 0600 for files) and use ordinary files.

For a Telegram observation rule, register `observe.json` above in the user
catalog and save this as `BASE/events/events.json`.

```json
{
  "sources": [{"id":"inbox","kind":"telegram","base_url":"https://api.telegram.org",
               "token_env":"INBOX_BOT_TOKEN","cursor_path":"inbox.cursor"}],
  "rules": [{"id":"observe-message","source":"inbox","workflow":"observe","input_template":{}}]
}
```

Save this version 2 grant as `BASE/events/source-grants.json`. Substitute the
lowercase SHA-256 of the exact saved `events.json` bytes. The account is the
identifier you have assigned to this bot.

```json
{"version":2,"grants":[{"source_id":"inbox","adapter":"telegram",
  "config_sha256":"EVENTS_JSON_SHA256","account":"inbox-bot","endpoint":"https://api.telegram.org",
  "operation":"getUpdates","channels":["123456789"]}]}
```

Pass a newline-terminated credential frame from your credential manager
through a private stdin pipe. Deliver the complete frame within 30 seconds.
The credential below is redacted.

```json
{"generation":1,"values":{"INBOX_BOT_TOKEN":"BOT_NUMBER:REDACTED_VALUE"}}
```

```sh
noko events serve --source-grants --remote-sources --runtime-environment-channel stdin
noko events list --local-root "$BASE" --output json
```

The first poll establishes a silent baseline. Telegram's offset acknowledges
the whole bot feed, so dedicate the bot to this reader and coordinate its
exclusive use across installations. Telegram and Matrix filter their
account-wide feeds to the exact chat or room IDs in the grant. Matrix uses
`sync`. Discord uses `channel.messages` and Slack uses
`conversations.history`, each with one channel that matches the source's
`channel`. Endpoint, credential slot and cursor are bound to the source.
Use a new source ID if the physical binding changes.

EOF after the complete initial frame retains that generation. On an open
channel a later, higher generation that names a granted credential slot
revokes the reader, even if it repeats the previous value. Use JSON `null`
for explicit revocation. Restart with the current grant and a complete
initial frame. Grants and workflow files contain identifiers and digests.
Keep credentials in the frame. Both `--dry-run` and `--read-only` validate
remote configuration and authority and skip credential acquisition,
remote I/O, durable writes and launches.

### Webhooky relay

For incoming stock relay records, use the same registered `observe` workflow
and the following source and rule.

```json
{
  "sources": [{"id":"relay-in","kind":"webhooky","plugin":"webhooky","hook":"relay",
               "network":true,"fetch_uuid":"REPLACE_WITH_SUBSCRIPTION_UUID"}],
  "rules": [{"id":"observe-hook","source":"relay-in","workflow":"observe","input_template":{}}]
}
```

```json
{"version":2,"grants":[{"source_id":"relay-in","adapter":"webhooky",
  "config_sha256":"EVENTS_JSON_SHA256","account":"relay-account",
  "endpoint":"https://relay.example.com","operation":"relay.stream","channels":[]}]}
```

```json
{"generation":1,"values":{"WEBHOOKY_BASE_URL":"https://relay.example.com",
  "WEBHOOKY_API_KEY":"REDACTED_KEY","WEBHOOKY_API_SECRET":"REDACTED_SECRET"}}
```

Replace the example endpoint in both files with the same exact HTTPS relay
origin. Start and inspect it with the remote source commands above. To accept
original signed HTTP frames, use this grant in place of the stream grant.
Use the original sender's numeric Host for `frame_authority`. The relay
endpoint and Noko's local listener each have their own connection authority.

```json
{"version":2,"grants":[{"source_id":"relay-in","adapter":"webhooky",
  "config_sha256":"EVENTS_JSON_SHA256","account":"relay-account",
  "endpoint":"https://relay.example.com","operation":"relay.verify","channels":[],
  "scope":"hooks","frame_authority":"127.0.0.1:8443","registration_sha256":"REGISTRATION_SHA256"}]}
```

Provision a private registration under `BASE/registrations`. Its filename
and `instance` are the same lowercase SHA-256 of the length-framed UTF-8 fields
in this order. Each field starts with its byte length as eight big-endian bytes.

```text
noko.events.relay-registration.v1
canonical absolute BASE
source_id
account
endpoint
fetch_uuid
relay.verify
scope
frame_authority
```

```json
{"instance":"REGISTRATION_FILENAME","source":"relay-in","scope":"hooks","kind":"hook",
  "profile":"svix-v1","key":"REDACTED_BASE64_SIGNING_KEY"}
```

Set `registration_sha256` to the lowercase SHA-256 of the exact private
registration bytes. Use the matching signing profile, `svix-v1` or
`timestamp-body-v1`. A signed feed forwards the original HTTP request bytes
as the record's string payload. A stock stream authenticates the connection.
Choose the operation that matches the feed. A reconnect can leave a gap if
the upstream relay does not redeliver missed frames.

### One reply to an inbound message

Use a Telegram, Discord or Slack reader and an independently authorized
worker in the active user catalog. For Telegram replace the observation rule
above with this rule, and refresh the source grant's configuration digest.

```json
{"id":"answer-message","source":"inbox","workflow":"answer-inbox",
 "input_template":{"replyText":"Received: {{ event.payload.text }}"}}
```

Save and register this single-file worker. The worker reads the rendered
input and replies to the original authenticated channel and message.

```json
{"id":"answer-inbox","nodes":[{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker",
  "version":"1","config":{"textTemplate":"{{input.replyText}}"}}],
  "steps":[{"id":"reply","nodeId":"reply"}]}
```

```sh
noko workflow register answer-inbox.json --output json
noko workflow catalog show answer-inbox
```

Save this as `BASE/events/reply-grants.json`. Set `source_grants_sha256` from
the exact source grant file, `catalog_origin` from the catalog detail's
`originId`, `sequence` from its snapshot sequence, and `workflow_sha256`
from its revision digest. The sequence in the example assumes the first
registration. Restoring earlier content creates a new sequence and requires
a new reply grant.

```json
{"version":1,"grants":[{"owner":"local:owner","source_id":"inbox",
  "source_grants_sha256":"SOURCE_GRANTS_SHA256","account":"inbox-bot","channel":"123456789",
  "rule_id":"answer-message","catalog_origin":"AUTHORITY_HEX/answer-inbox","workflow_id":"answer-inbox",
  "sequence":1,"workflow_sha256":"WORKFLOW_SHA256","capability":"telegram.inbox","operation":"sendMessage"}]}
```

Use `channel.messages.create` for Discord or `chat.postMessage` for Slack,
with the corresponding `ADAPTER.SOURCE_ID` capability. Feed the same
credential frame used by the reader.

```sh
noko events serve --source-grants --remote-sources --chat-replies --runtime-environment-channel stdin
noko events list --local-root "$BASE" --output json
noko events replies --local-root "$BASE" --output json
```

The event log's `dispatched` outcome records the session. Inspect its reply
state separately. A reply in `dispatch_started` can include an attempt with
an unknown outcome, for example when the provider received a POST and the
connection failed before confirmation. Restart preserves that uncertainty
and does not resend. Review the provider's own records before taking separate
action. Revocation stops new sends and cannot retract bytes already transmitted.
Keep `BASE/sessions` private. Reply writers use SQLite DELETE journaling.

### Restart and archive

The source settles a cursor only after its pending work is durable. On
restart it resumes that work before polling again. An interrupted first
Telegram baseline can leave an unresolved attempt. Check that state before
provisioning another binding.

Stop every owner and emitter before archiving the log. Keep `sources.v1`,
including its remote seen index, and retain the exact receipt generation
referenced by any pending source head. For replies also retain the private
session store. Trusted overlap remains suppressed after receipt rotation by
the retained index. If retained evidence is missing or storage reaches its
bound, the owner holds progress for operator review.

## Notes

`init`, `receive`, `deliver`, `ack` and `reconcile` write the ledger. `events replay` reads that
ledger. `validate`, `list` and `replies` also only read. `schedules` reads events.json from NOKO_EVENTS_OFFLINE_ROOT, an absolute private
directory. `noko events --help` prints the ledger actions and `occurrence`, `noko events validate --help` its own.
The options of the others are printed by `noko events occurrence --help`, `noko events emit --help`,
`noko events serve --help`, `noko events list --help` and `noko events schedules --help`.
`emit` and `serve` record what each rule did in receipts.jsonl in the events root, and an event that
is recorded there is suppressed on ordinary delivery for the same source, event and rule. A payload with so many values that its record could not be read
back is refused before anything runs, with the size limit message. The log holds 64 MiB. A rule whose records would not fit starts
nothing and reports `receipt log full`; events that are already recorded still answer. To make room,
stop every `serve` and `emit`. Archive `receipts.jsonl` together with its `redispatch.v1` journal,
when present. Keep the archive as the record of what ran. An event found only in an archive runs
again on ordinary local delivery. Remote source overlap uses the retained
seen index described above.

`events list --receipt-id ID` reads the exact decoded receipt ID, including older IDs. It returns
the last physical match after validating the complete log and refuses conflicting matches. The
read-only view reports `replayed: false` for both original and redispatched receipts. Use the emit
result or the raw log to inspect redispatch lineage.

Redispatch explicitly requests one new run of the rule named by an original webhook receipt. Use
its source, an explicit matching catalog scope (`project` or `user`), and a retry key of 1 to 128 ASCII
letters, digits, dots, underscores or hyphens. Use the exact key again to look up or recover that
request. A different key requests another run. The same key with changed selected inputs, authority
or grant is refused. File options, previews and other emit modifiers are unavailable in this form.

Redispatch revalidates the original receipt and current workflow. It refuses ambiguous history,
redispatched children, scheduled and gateway routes, and workflow nodes outside the supported
literal, pass, fail, sleep and explicitly granted agent routes. Agent launches require a fresh
complete launch grant, including on retry. The payload supplies template data. Redispatch grants
no reply, bot, persona or message capabilities. The new receipt preserves the original envelope
and carries `original_receipt_id` and `request_digest`. A committed retry returns the same receipt
with `duplicate: true`.

An interrupted redispatch with an uncertain outcome never starts again with that key. A retry
can publish an already confirmed result when its binding still matches. Keep pending or damaged
evidence for offline reconciliation before considering a new request.

`events schedules cancel` rejects both `--dry-run` and `--read-only` as usage errors. Use
`schedules list` or `schedules inspect` to read schedule state.


A record that could not be written whole is cut off. If the cut fails, the log is reported as
possibly damaged. It is not always refused: what remains may still read, and an event with no whole
record there runs again as soon as it is delivered again. Stop every `serve` and `emit` and hold
back senders. Copy receipts.jsonl beside itself and keep the copy. Then check the last line of the
log: keep every complete record, including a last one that only lacks its line feed, and remove
nothing but an incomplete last line.
If the cut works but cannot be synced, the report says the removal is not confirmed durable.
A report that a workflow ran without a receipt, in any of these cases, means that sending the event
again may run it again. A scheduler never offers such an occurrence a second time by itself.

Exit 0 success, 1 failure or reported diagnostics, 2 usage.
