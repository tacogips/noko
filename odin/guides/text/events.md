# noko events

Receive, replay and serve events. The explicit local ledger and recorded sources
work offline. Live readers and chat replies require separate grants and a build
with the relevant adapters.

## Commands

```text
noko events init --store ROOT --instance ID [--bind BINDING]...
noko events receive --store ROOT --instance ID --source ID --event ID --cursor N --file NAME
noko events replay --store ROOT --instance ID --source ID --event ID
noko events deliver --store ROOT --instance ID --source ID --event ID --cursor N --token TOKEN [--sink SINK --revision R]
noko events ack --store ROOT --instance ID --source ID --event ID --cursor N --token TOKEN [--sink SINK --revision R]
noko events reconcile --store ROOT --instance ID --source ID --event ID --cursor N --token TOKEN --sink SINK --revision R --action retry|quarantine
noko events occurrence --store ROOT --instance ID --routine ID --cursor N --at INSTANT --zone ZONE
  (--cron EXPR | --every INTERVAL) --active N --queued N [--accept] [POLICY OPTIONS]
noko events schedules list [--output FORMAT]
noko events schedules inspect|cancel ID [--output FORMAT]
noko events validate [--scope user|project|auto|all] [--output FORMAT]
noko events emit SOURCE_ID (--event-file PATH | --file PATH) [--scope SCOPE] [--output FORMAT]
  [--mock-scenario PATH] [--dry-run|--read-only] [LAUNCH GRANT]
noko events emit SOURCE_ID --scope project|user --redispatch RECEIPT_ID --retry-key KEY
  [--output FORMAT] [LAUNCH GRANT]
noko events serve [--scope SCOPE] [--limit N] [--routine-store ROOT]
  [--dry-run|--read-only] [--mock-scenario PATH] [LAUNCH GRANT]
  [--runtime-environment-channel stdin] [--source-grants [--remote-sources [--chat-replies]]]
noko events list --local-root BASE [--status dispatched|skipped|failed] [--limit N] [--output FORMAT]
noko events list --local-root BASE --receipt-id ID [--read-only] [--output json]
noko events replies --local-root BASE [--limit N] [--output FORMAT]
```

SCOPE is `project|user|all|auto`. FORMAT is `json|jsonl|text|table`.
A launch grant supplies `--authorize-launch --claude PATH --workdir DIR --home DIR`.
It can also set `--model NAME`, `--max-agent-sandbox read-only|workspace-write|danger-full-access`,
`--max-steps N` and `--deadline-ms N`. Event text reaches the agent. With
`danger-full-access`, anyone who can post an event can direct an agent that runs
commands as you.

## Examples

```sh
noko events init --store "$ROOT" --instance "$INSTANCE"
noko events validate --output json
noko events emit hook --event-file payload.json --dry-run
noko events list --local-root "$BASE" --output json
```

## Notes

### Local effects and help

`init`, `receive`, `deliver`, `ack` and `reconcile` write the explicit private
ledger. `replay` reads it. `occurrence` previews a due occurrence unless
`--accept` is supplied. `validate`, `list` and `replies` only read.
Set `NOKO_EVENTS_OFFLINE_ROOT` to the absolute private directory holding
`events.json` for `schedules list`, `inspect` and `cancel`. Cancel writes
schedule state and rejects both preview flags as usage errors.

`emit` submits one event to configured rules. `serve` opens a loopback listener
and can fire cron sources and active routines from `--routine-store`. Keep the
readiness frame on stderr private because it contains the listener's bearer.
The `--limit` counts suppressed inputs too. Both commands can start workflows
and record rule outcomes in `receipts.jsonl`. Use `--dry-run` or `--read-only`
to suppress durable writes and launches.

`noko events --help` lists ledger actions and occurrence. Get exact options
with `noko events occurrence --help`, `noko events validate --help`,
`noko events emit --help`, `noko events serve --help`, `noko events list --help`,
`noko events replies --help` and `noko events schedules --help`.

### Source and reply authority

The default event root is `$HOME/.noko/nokoapp/events`. Set `[paths].event_root`
in Noko's `config.toml` for a custom canonical absolute `BASE/events`.
Keep directories and files private (0700 and 0600). Live mode needs ACL-free
`BASE` and private event paths. Keep `BASE/sessions` private for replies.

`--source-grants` reads `source-grants.json` beside the resolved `events.json`.
Grants bind one source and the SHA-256 of the exact configuration bytes.
File-change takes a silent first scan. Recorded Telegram, Discord, Slack,
Matrix and Webhooky sources read complete JSONL lines under `recordings`.
Append recordings without rewriting consumed bytes.

`--remote-sources` requires `--source-grants` and
`--runtime-environment-channel stdin`. Version 2 grants pin account,
endpoint, operation and channels. Remote chat readers use a silent first poll.
Dedicate the Telegram bot to this reader because its offset acknowledges
the whole feed. Webhooky uses `relay.stream` or `relay.verify` according to
the feed, and reconnects can leave gaps.

Send credentials only in a newline-terminated generation frame over private
stdin within 30 seconds. EOF after the initial frame retains that generation.
A later higher generation naming a granted slot revokes the reader, including
a repeated value or explicit JSON null. Restart with the current grant and a
fresh initial frame. Both preview flags validate remote configuration and
authority while skipping credential acquisition and remote I/O.

`--chat-replies` also requires `--remote-sources` and `reply-grants.json`.
The reply grant binds the source grant, account, channel, rule, operation and
exact worker revision. Restoring earlier workflow content needs a fresh grant.
`dispatched` in the event log records a session. Use `noko events replies`
to inspect the reply separately. A reply in `dispatch_started` can have an
unknown outcome. Restart preserves it without resending. Check the provider's
records before acting. Revocation stops new sends.

### Receipts, retry and recovery

Ordinary delivery suppresses a recorded source, event and rule. The log holds
64 MiB. A new rule whose records would exceed that bound reports
`receipt log full` before it starts. Oversized receipt payloads are also refused
before a rule starts. Use `--receipt-id` for the last exact
match in the validated log. Conflicting matches are refused.
The read-only view reports `replayed: false`. Inspect redispatch lineage in
the emit result or raw log.

Redispatch requires an original webhook receipt, its source, an explicit
matching catalog scope and a key of 1 to 128 ASCII letters, digits, dots,
underscores or hyphens. Reuse the exact key to recover the same request.
A committed retry returns `duplicate: true`. A retry with an uncertain
outcome cannot start again with that key. A new key requests a new run.
Redispatch revalidates the current workflow and launch grant and carries
no reply authority.

Before archiving or repairing a log, stop every `serve` and `emit` and hold
back senders. Preserve `sources.v1` and its seen index, the receipt generation
referenced by any pending source head, the `redispatch.v1` journal and the
private session store for replies. A source resumes durable pending work
before advancing its cursor. Missing evidence can hold progress for review.
Local events found only in the archive can run again. Trusted remote overlap
is suppressed by the retained index.

If a receipt is incomplete, keep a copy of the log and preserve every whole
record, including a complete final record without its line feed. Remove only
an incomplete final line. If a workflow may have run without a durable receipt,
reconcile before resending. The scheduler does not offer that occurrence again
on its own.

For complete setup, grant and credential examples, and the archive and repair
procedures, see `docs/operations/event-sources.md` in the Noko repository.

Exit 0 success, 1 failure or reported diagnostics, 2 usage.
