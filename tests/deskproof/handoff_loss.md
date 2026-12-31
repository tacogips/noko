# Parked Prepare expiry model

`handoff_loss.qnt` covers the ordinary and serial-ceiling words in the
[reviewed design](../../docs/migration/deskproof-handoff-loss.md). Both use slot 0,
generation 1, hub seed 0 and ticket 1. The ordinary start takes serial 1 and the
ceiling start takes serial 72057594037927935. The writer owns the pinned store
through its refusal. The parked parent can observe the child's published
report only after release. The broken parent write then leaves the slot in
failed quarantine, including after the sole exact reap and refused recovery.

## Schedules and invariants

Run the following directed cases under `init` and the corresponding
`serial_`-prefixed names under `serialInit`.

| Directed run | Loss sample | Completion relative to dispatched row 9 |
| --- | --- | --- |
| `held_completion_late_run` | Held | After row 9. Child exit follows row 11. |
| `free_completion_early_run` | Free | Before the loss sample. The preimage bracket straddles expiry, with release between the preimage and loss probes. Child exit precedes row 9. |
| `free_completion_late_run` | Free | After row 9. Release falls between the loss probe request and its sample. |
| `held_completion_early_run` | Held | After the atomic sample but before row 9. The postimage probe sees free. |

`step` uses the same enabled edges as the directed schedules. Check
`exclusionThroughDecision`, `freeAfterRelease`, `reportOrdering`,
`monotoneProbes`, `classificationStable`, `noGrant`, `noStoreEffect`,
`noPrematureInternalUpdate`, `noPrematurePublicUpdate`, `failedQuarantine`,
`noFailedReuse`, `wordProjection`, `progressBits` and `noDeadEnd` under both
initializers. `safe` is their conjunction. Check definedness separately.
The 34 probe occurrences have three bits each. Eleven replies and 18 other
steps bring the bound to 131 advancing edges after init. Each consumes its own
previously unused bit. The only stutter is after recovery. This progress
argument assumes the specified requests, deadline advance, returning calls and
scheduled participants. Actual timeout, missing receipts and cleanup failure
leave the corresponding evidence open.

Each mutant step relation selects one change. Refute the indicated invariant
with both initializers and retain the valid prefix and first failing edge.

| Step relation | Invariant | First failing edge and expected difference |
| --- | --- | --- |
| `stepReleaseLive` | `exclusionThroughDecision` | `beginPrepare` drops ownership while the live callback waits. |
| `stepRetainLock` | `freeAfterRelease` | `release` leaves ownership held. The same mutation can carry the held lock through completion, violating `reportOrdering` there. |
| `stepEarlyReport` | `reportOrdering` | `writeResult` publishes from `ReturnedFalse` before refusal. |
| `stepGrantAfterExpiry` | `noGrant` | The loss reply records an ack. |
| `stepPublishWhileParked` | `noPrematurePublicUpdate` | The loss reply exposes public Requested while the write is parked. |
| `stepChangePair` | `classificationStable` | The broken reply changes the settled pair to Indeterminate. |
| `stepFailedReuse` | `noFailedReuse` | Recovery accepts reuse and publishes Idle despite the failed latch. |

Keep the prescribed Rust 1000 × 60 simulation at seed 12345 and Rust-first
20000 × 60 refutation at seed 42. Sixty edges cover a prefix once probe edges are
counted individually. For verdicts requiring later edges, record a separate
depth of 140 at the prescribed seeds and sample counts, alongside the
60-edge evidence and complete directed runs. The coordinator owns readiness,
the formal wrapper, exhaustive Veil checks, log paths and final exits.

## Independent inventories and proposed replay fields

Generate the original typed inventory from
`physical_expiry_pre_sync_regression_run` and
`physical_serial_expiry_pre_sync_regression_run` in `handoff.qnt`. Generate the
physical inventory independently from this module. Join on start
(`init` ↔ `physicalInit`, `serialInit` ↔ `physicalSerialInit`) and the ordered
dispatched operands. Compare results after the join. Keep each occurrence of
`x.dispatched` and its `x.last` together with the once-only `x.op`, `x.operand`, logical
`x.row` and `x.history`. Project every internal edge to epsilon. In particular
`brokenInput` starts the requested fault sequence and its eventual reply emits
row 11 once. The exit, wait, block, recovery and stutter belong to the separate
continuation. Record them as extra physical edges.

For typed comparison, assemble the logical projection at each dispatched
cut. Use the model's offer, key, counters, ticket, accepted ticket, generation,
binding, mode and serial fields, and copy its event and history. The logical
phase is Idle through row 4, Enqueued at row 5 and Active thereafter.
`reviewed` starts at 4. Use the single binding for frozen and actual, map
named/saved to disk/durable, and use child, pending, nextSession, owner,
referenceHeld, logicalStop, logicalStatus, failure and observed. Logical live
stays true through row 8 and loss is expiry from row 9. Symbolic pid and birth
enter at 6 and remain through the dispatched word. The fixture has
`physical = true`, zero elapsed, no ack, peer, winner, send cut or wait receipt;
every remaining effect flag is false and issued is zero. Include every original
typed field and its history, reporting each inequality. Keep the reference
inventory and its checks on every original word. Through 8, each dispatched
input advances the reference once. Deadline and the child's refusal chain
leave it fixed, then 9–11 each advance it once. Each reference word admits both
early and late release schedules. Enumerate both directions and report
unmatched words or edges, empty matches, and all extra continuations.

Bind physical evidence independently to the same start, row, request hash,
slot, generation, ticket and child pid/birth. Preserve raw clock brackets,
deadline, store and record pins, occurrence indices and receipt identities.
Symbolic pid/birth values of 1 denote the one bound child. They are never
substitutes for native identifiers.

| Source and occurrence | Proposed comparison |
| --- | --- |
| Selection and spawn (groups 1–2) | Offer/take operands, allocation, owner and binding, selected image, slot, child identity, spawn bracket, deadline and pinned Intent. |
| Group 3 pre/post, hook probes in group 4, and action probes where evidenced | `probeRow`, site and occurrence, request/sample/return clock regions, held/free outcome, correct pin, immediate errno and checked unlock/close. Compare all recorded probes in source order, with the four Intent sync occurrences at 6, the enterKey sample at 7, Before_File_Sync at 8 and After_File_Sync at 11. At 9 keep the action sample, companion projection and raw post sample distinct. At 10 keep the report probe distinct from the before and after images. |
| Groups 3–4 store and records | Original selection, raw image and independent readback, next 1, zero rows, run-1 absence, named and saved Intent, sealed Prepared candidate, EINVAL at the second Prepared hook, restoration, retained temporary and predecessor, no rename or directory sync. |
| Group 5 channel and wire | Open while parked, closed on stop, no ack events, receipt, reservation, run directory, Start, dispatch, issue or journal. |
| Group 6 callback, result and completion | Exact Prepare/session 1, live entry and false return at or after deadline, matching identity and Intent. Distinct pinned result `false/Starting/0/AdmissionInterrupted` and completion, one observation at 10 and stable rereads. Keep callback, report readiness and process exit separate. |
| Group 7 and continuation | Logical stop obligation from 9, internal Pending and zero stop_at while parked, failed latch and internal Requested with nonzero stop_at at 11, unchanged public busy Pending. Exact exit 1 and raw wait 256 authorize the sole reap. Then blocked Indeterminate and recovery refusal preserve the quarantined state and disk. |

Join probe intervals by feasible partial order. The sampling point must lie
within its own request/return bracket. Allow both placements of overlapping
or tied evidence when consistent with source order, the deadline and the
child chain. Preserve every consistent schedule and reject an empty set.
Callback return bounds refusal from below and completion bounds release from
above. Missing brackets, pins, action samples or cleanup receipts leave the
affected observations open. Keep the first failed comparison and the full
preimage. At row 10 the logical key stays held and the independently sampled
physical lock is free. Preserve that inequality and the open exact replay
gate. The model and this proposed field mapping carry no acceptance verdict.
