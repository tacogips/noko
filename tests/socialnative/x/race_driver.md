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

Inspector command `inspect-race-journal INTENT CONFIRM` uses only
`NOKO_X_RACE_DIR_FD` and the existing synthetic journal key on the same pinned
directory. It never sends or creates journals. Return one newline-terminated
JSON object with `records` and `bindings`. The record keys are `Preview`,
`Consumed`, `Action`, `Claim`, `Receipt`, and `Resolution`; each value is
`Missing`, `Partial`, `Invalid`, or `Verified`. Partial means a private
zero-to-short file observed while held at a controlled publication
checkpoint, with no authenticated fields inferred. Bindings are the
independently validated fixture and record expectations needed by the
oracle. Verified records must use the existing authenticated inspector
primitives and check the actual expected journal coordinates and relations.
No key, raw tag, confirmation, credential or payload appears in the output.
Inspector and fault-control details may be extended before integration to
match the independent oracle's fixture expectations.
