# Native X race driver fixture contract

The journey launches the existing standalone X driver with its normal private
session, CA, loopback port, command arguments, and synthetic clock. The
following environment variables belong to the test build guarded by
`NOKO_X_RACE_AUDIT`. A malformed or incomplete capability fails the
invocation. An ordinary invocation without the variables keeps its existing
behavior and output.

| Environment variable | Value |
| --- | --- |
| `NOKO_X_RACE_EVENT_FD` | Decimal inherited read/write event descriptor |
| `NOKO_X_RACE_TICKET_FD` | Decimal inherited read/write shared ticket descriptor |
| `NOKO_X_RACE_DIR_FD` | Decimal inherited read-only pinned session/effects directory descriptor |
| `NOKO_X_RACE_NONCE` | Inspector-only 64-digit lowercase hex commitment nonce |
| `NOKO_X_RACE_PARTIAL` | Inspector-only record kind during that record's exclusive-open hold |
| `NOKO_X_RACE_HOLD` | Optional single checkpoint name, with ordinal where shown below |
| `NOKO_X_RACE_READY_FD` | Inherited pipe write end for the one-byte readiness acknowledgement |
| `NOKO_X_RACE_RELEASE_FD` | Inherited pipe read end for the one-byte release |

Use `pass_fds` for precisely the descriptors in use. Event and ticket files
follow [the race ABI](race_events.md). The parent initializes the header and
retains the expected binding separately. Compare the inherited directory pin
with the actual descriptor used by X effects and by the inspector, including
directory type, owner, mode 0700, device and inode. Use the actual effects
descriptor when mapping. Reject incompatible descriptors or bindings, and
seal only after execution, cleanup and callback join. Close the inherited
descriptors before exit. No product options, secrets, additional journal
operations on an apply path, external I/O or changes to the loopback Seatbelt
profile are part of this capability.

Checkpoint names are `Before_Consume@0`, `After_Consume@0`,
`After_Action_Claim@0`, `After_Phase_Claim@1`, `Before_Wire@1`,
`After_Receipt@1`, `Consumed_Missing`, `Resolution_Missing@1`, and
`Exclusive_{Consumed,Action,Claim,Receipt}` or
`Written_{Consumed,Action,Claim,Receipt}`. The last two forms are scoped to the
named journal record, after successful exclusive open before any payload
write, or after its complete write before writer sync, respectively.
Missing checkpoints follow the actual read result, before its caller
continues. `Resolution_Missing@1` is after the outstanding Claim 1 path's
Receipt and Resolution reads. A checkpoint sends ASCII `R` once and requires
ASCII `G` before continuing normally. EOF, duplicate arrival, an unexpected
byte or deadline expiry fails the fixture. Holds must honor the driver's
original ten-second deadline. The original interrupting
`NOKO_X_DRIVER_CUT` stays separate. No barrier descriptors or checkpoint
are present on either unrestricted apply.

The read-only command `inspect-race-journal INTENT CONFIRM` follows
[inspector wire v1](race_inspect.md). Pass only the directory pin and the
original Preview confirmation, with the nonce in `NOKO_X_RACE_NONCE`.
There is no mode or nonce argument. When the native writer is held immediately
after exclusive open, supply only that record's kind in `NOKO_X_RACE_PARTIAL`.
Truncated preexisting Consumed must be Invalid. No inspection syncs or creates
files, so a held pre-sync publication remains under the writer's control.

The runner derives leaf names and commitments from the input recipe, compares
independent descriptor-relative inventory and ACL observations to the
inspector's metadata and byte fingerprints, and maps the authenticated
projections to the oracle's `Record` values. The existing irreversible journey
can have the empty Resource lock for this operation from earlier sends.
Inventory preserves and checks that inode across the pair. Fresh controls
use separate private sessions.

The directory FD in the oracle fixture is the inherited numeric descriptor
the native event reports for effects operations. The driver must use that
same pinned descriptor for effects I/O, after checking it against the opened
session. Merely checking the inode and using a different unreported
descriptor leaves the actor binding incomplete.

`drop-race-create-post-right` is test-build-only and requires the same
directory pin. Replace only the synthetic xw fixture policy with a policy
that lacks right 18. Use the current observed generation and the local
fixture provider, without remote verification, keychain access or changing
the intent evidence. Successful exit is zero with empty stdout and stderr.
The next standalone apply must hit the actual X current-right check.

## Python oracle integration

`audit_pair(event_files=..., bindings=..., fixture=..., peer=...)` receives two
immutable event files and two `Binding` values in submission order. The Python
runner initializes the wire header and reads the sealed bytes after the
children and peer handlers finish. The first event slot is at byte 192.
Each slot has the 160-byte structure in [race ABI v1](race_events.md).
Send no acknowledgement capability on the two unrestricted applies.

The `Fixture` value carries the directory FD numbers, both wall times, issued
monotonic tick, per-role operand commitments, inspected records, independent
initial and final inventories, and the pinned leaf commitments. The runner
issues the supplied wrong confirmation independently. It reserves parent
tickets by native atomic increment on the same mapped 64-bit ticket as Odin.
Tickets reserved for peer accept, full request and first response bytes are
supplied in `Peer`; controlled acknowledgement, reap and release tickets go
in `Fixture.barrier_tickets`. Monotonic timestamps also record the parsed
head, completed body, and reply completion. The usual peer callback handles
the original request and sends the original response bytes. The held POST
blocks immediately before response writing, outside the peer mutex. No
Authorization value is included in the oracle input.

The oracle returns a `Prediction` with a one-based winner, two ordered
`Row` values and event bounds. The runner flushes the prediction or an
insufficient-evidence diagnostic before interpreting the pair's terminals.
`verify_control` checks the expected causal row and `verify_hold` checks the
ordinary held prefixes. The four exclusive-open and four full-write
controls also tie the held inode to final publication. Held standalone
status runs have separate event files and counters and use `audit_status`
and `verify_terminal`.

After each pair, run operand-free status and identical apply at +301 in
that order. `Settlement` contains a `Terminal` for each and its own
authenticated inventory and zero-traffic `Peer` snapshot after each call.
The status stream is audited independently and the reapply stream must
seal without create, lock or exchange operations. `verify_pair` compares
the two raw apply terminals and both settlement calls against the
prediction. The original singleton `take`, `write_wire`, and two historical
header predicates run on the same pair, including on an audit failure.
The frozen safe4 and attach1 extracts remain insufficient evidence.
After a successful native audit, the runner requires rejection of altered
copies of the captured slots, fixture, peer or terminals. The actual
captured sample is retained as the source of the prediction. A separate
inspector control passes a foreign pin and omits the nonce on a healthy
approval, then checks the original authenticated snapshot and zero traffic.

For standalone faults, call `audit_fault(event_file=..., binding=...,
fixture=..., peer=..., fault=...)`, then `verify_terminal(row=..., terminal=...,
forbidden=...)`. The typed fault names are `missing-grant`, `unused-expiry`,
`lock-unsafe-mode`, `lock-symlink`, `truncated-consumed` and
`bad-consumed-mac`. The expiry control pre-seeds its empty private submission
lock, then requires the real locked freshness check and unchanged inventory.
The short and bad-MAC controls seed Consumed through the original interrupting
cut, then mutate just that independent fixture before the audited apply.

Use `probe.py --driver DRIVER --work-root PRIVATE_RUN --race-report REPORT`
for the full journey with the instrumented driver. REPORT is a new JSONL
file, or omit it to use the foreground log. Retain the complete foreground
log and terminal exit. The collection-only command uses neither race capability.
