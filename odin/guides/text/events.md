# noko events

Receive, replay and serve local events in a private event ledger. Everything is offline.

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
noko events serve [--limit N] [--dry-run|--read-only] [OPTIONS]
noko events list --local-root BASE [OPTIONS]
noko events replies --local-root BASE [OPTIONS]
```

## Examples

```sh
noko events init --store "$ROOT" --instance "$INSTANCE"
noko events validate --output json
```

## Notes

`init`, `receive`, `deliver`, `ack`, `reconcile` and `emit` write the ledger. `validate`, `list` and
`replies` only read. `schedules` reads events.json from NOKO_EVENTS_OFFLINE_ROOT, an absolute private
directory. `noko events --help` prints the ledger actions and `occurrence`, `noko events validate --help` its own.
The options of the others are printed by `noko events occurrence --help`, `noko events emit --help`,
`noko events serve --help`, `noko events list --help` and `noko events schedules --help`.
`emit` and `serve` record what each rule did in receipts.jsonl in the events root, and an event that
is recorded there never runs again. A payload with so many values that its record could not be read
back is refused before anything runs, with the size limit message. The log holds 64 MiB. A rule whose records would not fit starts
nothing and reports `receipt log full`; events that are already recorded still answer. To make room,
stop every `serve` and `emit`, make sure no sender will deliver an old event again, and rename
receipts.jsonl to an archive name in the same directory. Keep the archive: it is the record of what
ran, and an event found only there runs again if it is delivered again. Nothing is removed
automatically.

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
