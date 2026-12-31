# noko events

Receive, replay and serve events with a private local ledger. Builds with remote source adapters can also poll admitted sources.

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

## Replies from live chat

Enable replies with `--source-grants --remote-sources --chat-replies
--runtime-environment-channel stdin`. A supported live Telegram, Discord or
Slack reader supplies the original channel and message. Select a registered
`noko/chat-reply-worker` workflow in the event rule and install a private
`reply-grants.json` beside `events.json`. Each grant pins the independent
source grant, account, channel, rule and exact active catalog revision. Send
the reader credential in the initial runtime frame.

The event root ends in `/events`. Use its parent as `BASE` in
`noko events list --local-root BASE` and `noko events replies --local-root BASE`.
The list shows which session was dispatched. Replies shows whether the
platform confirmed the send. After an interrupted send, `dispatch_started`
can persist. Check the original conversation before taking manual action.
The reply worker can spend authority only while serving its live source.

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
again if it is delivered again. Nothing is removed automatically.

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
