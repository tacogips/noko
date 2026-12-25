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
Exit 0 success, 1 failure or reported diagnostics, 2 usage.
