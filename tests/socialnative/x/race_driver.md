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

Inspector command `inspect-race-journal INTENT CONFIRM MODE NONCE` uses
`NOKO_X_RACE_DIR_FD` and the synthetic key from the pinned store. NONCE
is 64 lowercase hex digits for the fixture commitment key. MODE is
`verify` for initial and settled evidence or `observe` for a controlled
hold. The inspector creates no journals and sends no requests. In observe
mode skip payload and directory sync so a pre-sync checkpoint remains
under the writer's control. Check bytes and authenticate complete records
in both modes. Pin and verify the exact approval times against the clock
index. Return one newline-terminated JSON object with these keys.

- `records` maps `Preview`, `Consumed`, `Action`, `Claim`, `Receipt`, and
  `Resolution` to `Missing`, `Partial`, `Invalid`, or `Verified`.
  Missing requires ENOENT. Partial names a short private inode, including
  the deliberately truncated fault fixture. The event evidence and
  schedule distinguish the fault from a short writer publication.
- `leaves` maps the same names and `SubmissionLock` and `ResourceLock`
  to their basenames. Derive names from the exact intent, ordinal and
  authenticated preview even for absent records.
- `bindings` holds the independent authenticated evidence expected by the
  oracle. Use the race ABI domains for commitments to verified record
  identifiers, plan, parent, tag, generation, wire, evidence, launch,
  owner, rights, and previous intent. Record ordinal, phase count,
  issued/expires/issued tick, category, acknowledged and the relation to
  the independently rebuilt fixture recipe. Bind the complete receipt to
  the exact selected response and the claim to the exact outbound body.
  Use metadata for partial records without inferring authenticated fields.
  The driver and oracle owners must agree on the binding field names and
  encoding. Keep keys, raw tags, raw confirmations, credentials and raw
  journal payloads inside the inspector.

`drop-race-create-post-right` is test-build-only and requires the same
directory pin. Replace only the synthetic xw fixture policy with a policy
that lacks right 18. Use the current observed generation and the local
fixture provider, without remote verification, keychain access or changing
the intent evidence. Successful exit is zero with empty stdout and stderr.
The next standalone apply must hit the actual X current-right check.

## Python oracle integration

`audit_pair(event_files=..., bindings=..., fixture=..., peer=...)` receives
immutable event bytes and `Binding` objects in role order. For unrestricted
invocations role order is submission order. Controlled cases assign their
slots in advance and run the schedules with each role as writer in turn.
The fixture dictionary provides typed synthetic coordinates, the expected
scripted action/response, exact pinned directory identity, initial/previous
inventory, the independently authenticated `preview` and `final`
inspections, the final shared `ticket_count`, and scheduled acknowledgements
when present. The wrong-confirmation fixture has `wrong_confirmation_role`.
Its caller uses the nonzero hex value `11` repeated 32 times, or `22`
repeated 32 times if that was the real confirmation. Unix monotonic
nanoseconds bind peer accept, full request receipt, release, reply start
and reply completion. Per-request observations retain method, authority,
path, content type, exact body, checked authorization boolean and exact
scripted reply bytes. They exclude the Authorization value. `pending`,
`unexpected`, `errors` and `overflow` are independent negative signals.

A successful prediction returns a JSON-safe object containing a one-based
`winner` and a `roles` array with entries in role order. Each entry has
`role`, `row`, exact `header`, `phase` (null for a header-only refusal)
and boolean `selected`. Use `busy`, `stale-missing`, `short-consumed`,
`action-missing`, `short-action`, `claim-missing`, `short-claim`,
`outstanding`, or `short-receipt` for clean Unknown rows. Other rows
represent verified completion or an evidenced denial. Error diagnostics
contain only oracle-owned messages. The harness flushes the prediction to
the report before it reads pair stdout or stderr. A failed audit is
recorded as insufficient evidence before any historical output check.

`verify_pair(prediction=..., terminals=..., settlement=..., forbidden=...)`
raises on a mismatch. Terminals are mappings with `returncode`, raw
`stdout`, raw `stderr`, and `error` (null for a normal subprocess
completion), or null for an absent result. Settlement includes raw
`status` and `reapply`, post-reap `inspection`, subsequent `comparison`,
`before`/`after` inventories, `peer_before`/`peer_after`, and a
capture error if any. The harness also checks the exact byte sequence and
historical headers, the original singleton request and wire predicates,
physical settlement, and the scheduled witness. The coordinator supplies
the offline oracle sensitivity controls for the captured cases.

The standalone fault controls use the same mapping ABI with one role
and require `audit_fault(event_file=..., binding=..., fixture=..., peer=...)`
and `verify_fault(prediction=..., terminal=..., forbidden=...)`. Fixture
input names the independently created fault, effective clock, journal
snapshots and inventories. Fault predictions are JSON-safe and never
qualify as clean overlap. The harness independently checks the exact fault
terminal and absence of sends.

Use `probe.py --driver DRIVER --work-root PRIVATE_RUN --race-report REPORT`
for the full journey once both integrations are present. REPORT is a new
JSONL file, or omit it to use the foreground log. Retain the complete
foreground log and terminal exit. The existing collection-only command
does not use either race capability.
