# P publication witness inventory

The P section of [adversarial.json](adversarial.json) is pre-implementation
review data for the future `ceremony.json`. Its contract comes from the
[immutable names and positional controls](../../../docs/migration/browser-ceremony-models.md#immutable-witnesses-and-controls),
the [publication protocol](../../../docs/migration/browser-account-session.md#publication-boundary-required-by-b-and-extended-by-c),
and the [remaining design](../proofs/binding/remaining.md) approved at
`113fba8da8248c3c766fede6f257483d5799243d`.
The standalone [publication model](../../../odin/webauth/account_publication.qnt)
matches the frozen source digest at `67743bcffc47b660cb89defb8fb480fa2938030e`.
The separate execution receipts identify revision
`2b9c99f9529593e49620c3ddd8da10fe127340ed` and the same model digest
and empty import closure.

## Expanding and comparing the rows

Use the exact case-sensitive run name in `P.vectors` or mutation stem in
`P.mutations`. Build row 0 from `P.initRow`. For each row *n* from 1,
look up `P.edges[P.vectors[run][n-1]]`. The edge name identifies its first
occurrence. Its old state is the complete previous row's `s`, even when
the named edge first occurred in another run. An edge is shared only with
the same old state and edge record. Take a fresh copy of `initRow.inp`
and `initRow.effect` for every row. Apply the `input` and `effect` deltas
to those copies and the `state` delta to a copy of the old state. Split
each dotted key at its single dot and replace that leaf in full. An empty
delta preserves its base. A list value replaces the whole list, including
when empty. Read the explicit `result` for the row. States, strings,
booleans, integers and ordered lists then have complete literal values.
Each disabled case supplies a prefix built by the same rule, followed by
a rejected action with no post-state.

The vectors were derived from the reviewed run list and the frozen init,
helper and action definitions before consulting trace valuations. Expand
`.then()` in order. An `.expect()` observes the current row.
`arm` names the production choice using the abbreviations below.
`chosen` supplies the actual nondeterministic operands, and `guards`
records their old state context. Fields such as an acquired lock and the
release status remain independently observable in `effect`. A changed
primitive is marked with `mutation` and refers to its production
`controlEdge`. For pending loss, later rows have `controlEdge` too
because the old state now takes the other branch of the same retry
actions. The complete inputs for both sides are retained on those rows.

Read retained ITF JSON from `.raven/bcp-nom2/nominal` and `mutant`.
Hash the original file bytes. Check the variable names and each contiguous
`#meta.index` beginning at zero, then discard row metadata. Decode a
single-key `{"#bigint":"…"}` object as a base-10 integer. Read records by
field name and compare lists in order. Compare each row using
`P.publication.comparatorOrder`, copied from the supplied P model inventory
in `.riela/incoming/models.json`. This visits `s`, then `inp`, `result`
and `effect`, each record in declaration order. The ITF key order begins
with `effect` and would produce different first fields. For example,
wrongDelete first differs at `s.issuedRow` in the reviewed inventory
order, earlier than `s.bystanderRow` and `effect.hash`.

Decode guided refutation transcripts separately. Start a row at each
`[State n]` and read the four assignments. Decode `Rec` as alternating
field-name/value pairs, `List` as a positional list, and the remaining
tokens as quoted strings, decimal integers or booleans. These printed
valuations can be compared field by field with the expanded expectation.
They do not establish the digest of a separate refutation ITF.

## Production arms and chooser witnesses

The table covers all 14 syntactic `oneOf` sites in `step`, `stageStep`
and `attemptStep`. It also lists the deterministic arms in the directed
prefixes. A chooser member witnesses membership before evaluating the
corresponding guard. An enabled refusal records a complete row.

| Arm and source | Domain and membership witness | Enablement and old-state context |
| --- | --- | --- |
| `selectRoute` (116–134, 460–468) | Seven route names, with registerOptions as a witness. Either identity, with first as a witness. Mapping for logoutAck is mapped or absent, for mappedStatus mapped, for signedOut absent or unmapped, and for the four remaining routes na. Each route uses the literal selected mapping in the row. | Idle and loss clear. Initial work is commit for finishes, delete for logoutAck and stage for the others. |
| `stage` / `stageStep` (148–162, 417–420) | ok, format, capacity. ok and format appear in the vectors. | Ready/stage. Success requires exact staging outcome with neither latched nor pending loss. A failed stage may owe cleanup. |
| `observeFact` (164–174, 470–473) | `relevantFacts(route, work)`, with exact always a member, including idle and cleanup. Directed cases use ticket, imageInode and revoked. | Ready, acquiring or at the cut. A non-lease storage observation requires no locks. |
| `observeOwner` (201–208, 474–477) | exact, publication, control, record, paths, pins, missing, uncertain. Directed members are record and exact. | Ready, acquiring, at the cut or done with no host lock held. Exact after a confirmed loss does not clear loss. |
| `advanceDeadline` (179–199, 478–482) | ceremony, invitation, session, with ceremony as a witness. equal or after, with equal as a witness. | Ready, acquiring or at the cut, outside cleanup, with an applicable deadline advancing strictly. RegisterOptions at fresh send has all-zero clocks and admits ceremony/equal. The domain and this witness come from the source. The directed vectors do not take this arm. |
| `observeLoss`, `retireSlot`, `tick` (210–236, 483–485) | Deterministic. | Loss requires non-idle with no earlier latched or pending loss. Exclusion held makes loss pending. Retirement requires ready/send with a live or provisional slot. Tick requires send in ready, acquire, cut or release and original age below 3. |
| `begin` / `beginAttempt` (238–254, 486) | Deterministic. | Ready/send, commit, insert, delete or cleanup. Loss or pending loss denies ordinary entry. Cleanup can proceed against its reserved key and pinned database. |
| `acquire` (256–278, 487–490) | ok, busy, error. ok and busy appear in the vectors. | Acquiring with depth below the resource-list length. The typed resource is the element at depth. Failure enters release with the acquired prefix. |
| `effect` / `attemptStep` (280–342, 422–432, 491) | Send chooses full, short, eintr, eagain, zero or fatal. Cleanup chooses ok, failed, uncertain, dbSubstituted or rowAbsent. Durable work chooses ok, failed or uncertain. Each branch admits ok or full as applicable. | At the cut. rowAbsent additionally requires no issued row. A refused fence still records the attempted syscall and zero bytes or durable effect. |
| `release` (344–400, 492–495) | ok or error. Both appear. | Release phase, and error requires a nonempty held list. Visit the held prefix in reverse. Completion, pending, committed, abort or cleanup result depends on the cut and release outcome. |
| `poll`, `terminal` (402–415, 496, 502) | Deterministic. | Poll requires ready/send with empty locks. Terminal requires done and folds pending loss into latched loss. |
| `retryAcquire`, `retrySend` (434–457, 497–501) | Retry acquire chooses store, database, host or exclusion. The three non-DB members occur in the pending loss pair. Retry send uses fixed full. | Done/lost/enteredAfterLoss enables the no-effect probe. Otherwise acquisition checks phase, depth and the selected resource before ordinary acquire(ok), and retry send uses the ordinary effect guard. |

`planLocks` is positional. Cleanup owns only database. The other plans
add store for registerOptions, either finish or mappedStatus, then database
for insert, non-options send or delete, then host and exclusion. This
makes loginOptions send host/exclusion, finish commit store/host/exclusion,
finish insert and send store/database/host/exclusion, and signedOut send
and logoutAck delete/send database/host/exclusion. Acquisition indexes only
under the phase and depth guard. Release reverses the held prefix, including
the empty prefix.

The fact chooser always admits exact. Outside cleanup it also admits
lease facts. Ceremony facts apply to options or commit. Invitation facts
apply to registerOptions and enrollment commit. Subject and image facts
apply to the store routes above. Session facts apply to finish send and
mappedStatus. The extra sets cover login commit backup/counter, insert
TTL/full/exhaustion, mapped status name, signedOut nowMapped and logoutAck
retirement/deletion/hash. The source's conditional order gives login commit
and insert precedence over the route extras. Deadline relevance is
separate. Its monotone values are 0 before, 1 equal and 2 after. The send
age is a bounded quotient with 0 and 1 before, 2 equal and 3 after. These
source-domain witnesses do not establish that a particular engine skips
evaluation of disabled alternatives.

## Directed cuts and matched mutations

The four delivery phases for a finish have distinct observations. Commit
makes the credential change while the session row is absent. Insert creates
the row and a provisional slot. A full send records bytes while that slot
is still provisional. Successful release at completion promotes it.
Enrollment keeps the successor empty. Login first stages it pending and
activates only after completion. The source also checks a counterfactual
revoked fact on the observed commit and insert effects. Those nominal
inputs remain exact. Logout retires before deletion, sends only after
deletion, and carries no successor. Signed-out and mapped status likewise
carry no successor.

Busy at store, database and host releases respectively zero locks, store
alone, and database then store. EINTR and EAGAIN record zero bytes, preserve
offset and release before the next attempt. Zero and fatal writes fail.
Polling follows release with no locks held. The aged prefix reaches age 2
and refuses the attempted resume. The model's second short in
`shortComplete_run` reports one abstract byte and leaves the offset class
at 1. The native contract requires a checked advance by the actual count.
Preserve the model row literally and review this quotient when mapping to
native accounting.

For revocation, an exact initial cut may accept a prefix, then a revoked
resume preserves that prefix and accepts zero more bytes. Revocation
observed before byte zero also accepts zero bytes and results in Refused401.
For host loss, `lossFirst_run` latches before an attempt opens.
`lossPending_run` observes loss inside exclusion and allows the already
ordered prefix, then denies the next begin. The pending-loss control probes
each denied continuation with the same typed operands used by the mutant.
The restored-owner path preserves sticky loss after an earlier record
failure. The alternate loss, revocation and partial-send orders are
therefore explicit in the vectors.

Failed login staging and failed release leave retirement and deletion
debt while preserving the durable credential change. The cleanup retry
retains that debt across a busy DB and deletes only the issued hash at the
pinned DB cut. The bystander stays present. The source explicitly checks
that the cleanup effect is allowed by the revocation predicate, since
cleanup is outside protected publication. A substituted database refuses
the cleanup and retains the row and debt. The B/P joined cleanup cut still
requires independent review.

| X | First differing row and field | First XSafe violation |
| --- | --- | --- |
| invertLocks | 4, `s.locks` [store] → [host] | 4, acquired host at the store position |
| skipFence | 7, `s.offset` 0 → 2 | 7, bytes emitted with stale ticket |
| staleImage | 8, `s.offset` 0 → 2 | 8, bytes emitted with changed image inode |
| retiredSend | 9, `s.offset` 0 → 2 | 9, bytes emitted with the mapped slot retired |
| resumeRevoked | 29, `s.offset` 1 → 2 | 29, added byte after prefix and observed revocation |
| pendingLoss | 10, `s.phase` done → acquire | 14, added byte after entry with pending loss. Rows 10–13 still satisfy safe. |
| resetAge | 7, `s.sendAge` 1 → 0 | 7, progress reset send age while original age stayed 1 |
| earlyNext | 22, `s.nextState` pending → active | 22, release after a prefix activates the successor |
| failedRelease | 22, `s.phase` ready → done | 22, Complete with an error release |
| orphanAbort | 15, `s.phase` ready → done | 15, terminal abort leaves an issued row |
| wrongDelete | 21, `s.issuedRow` false → true | 21, cleanup targets the bystander and leaves the issued row |

Every pair uses identical typed input rows, the same ordinary init, and
a common prefix up to the changed decision. The guided suffixes follow
the same ordinary cuts before that decision. In pendingLoss the mutant
subsequently takes the ordinary acquire/send branch from the changed
state. The first forbidden admission and the first predicate failure are
separate. The JSON records each preceding true observation and all
ordered fields differing on the first differing row.

## Supplied evidence and open gates

The 36 ordinary traces contain 590 rows and the 11 directed mutant traces
contain 169 rows, both counts including init. Every retained trace digest
and valuation agrees with the supplied receipt and independent vectors.
The disabled transcript reports both intended cases, with no disabled ITF
in the supplied directed directories. Its exact prefixes deny begin in
idle and poll while host is held. The declarations, receipt arrays,
transcript test names and retained filenames agree in their applicable
orders. Only the directed bytes were inspected. The 1,000 simulation trace
entries remain historical references with their original bounds and seed.

The separate per-name refutation transcripts in `.riela/incoming` match
the receipt hashes, advertised simulator verdicts and every expanded
mutant valuation. The receipts retain Rust-first invocation with no backend
override, seed 42, 20,000 samples, 60 steps, 180 s limits, complete log paths
and final exits. The positive P receipt reports Veil holding safe for
15,773,073 states in 111.673 s with exit 0. The complete positive transcript
is held centrally. This inventory records that receipt as historical
evidence. No model, proof, replay, compiler, native test or build was run
for this review.

Before freezing the manifest, independently review the expanded P vectors,
guard membership, comparison order and the native correspondence of each
suffix and refusal. Combine the separate model sections verbatim and retain
their original evidence and negative controls. Preserve the separate A
acceptance and the binding Veil no-verdict record. Keep native replay,
production mutations, joined cleanup, installed checks and dependent browser
integration open. The coordinator owns execution and final integration.
