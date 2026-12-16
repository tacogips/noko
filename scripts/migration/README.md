# Riela migration queue

Run the recovery kernel, durable journal and CLI integration in order.
Start with a fresh checkout, pinned submodules and full history.
Set RIELA_SOURCE to a local clone of Riela if it is outside ../riela.
Run from the repository root.

```sh
sh scripts/migration/start.sh
```

The queue holds a checkout lock and records one JSONL log per session
under .raven/durable. A rejected design goes back to Astra.
Terra revises failed implementations. Neon reviews the resulting code.
Only a completed session with a positive acceptance result advances.
An explicitly failed session is retried after a minute. Cancellation
or a missing final event requires inspection of the existing session.
Check the log and live process before any restart. There is no automatic
commit, merge or deployment. The coordinator verifies each candidate
against the current migration branch and integrates it separately.

## Independent lanes

Use separate checkouts so each proof gate, log, generated plan and command
has a single writer. The default is `durable`. Launch the other two with
`NOKO_LANE=authoring sh scripts/migration/start.sh` and
`NOKO_LANE=providers sh scripts/migration/start.sh`. Each advances through
three reviewed packages. Merge the pure contracts first. When combining host
changes, rerun the complete CLI and loopback regression matrix on the merged
tree. A green branch does not cover a competing change to the same adapter.
