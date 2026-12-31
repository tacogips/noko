# H worker handoff witness inventory

The H section of [adversarial.json](adversarial.json) is pre-implementation review
data for the future `ceremony.json`. The [remaining design](../proofs/binding/remaining.md)
was reviewed at `113fba8da8248c3c766fede6f257483d5799243d`. The normative names
and forbidden observations come from [Immutable witnesses and controls](../../../docs/migration/browser-ceremony-models.md#immutable-witnesses-and-controls).
Custody and shutdown follow the [publication boundary](../../../docs/migration/browser-account-session.md#publication-boundary-required-by-b-and-extended-by-c)
and the [worker contract](../../../docs/migration/browser-ceremony-models.md#2-worker-and-custody-before-any-service-exposure).
The standalone [handoff model](../../../odin/webauth/account_handoff.qnt) has the
source digest recorded for `67743bcff` in the supplied model inventory, with no imports.

## Mechanical expansion

1. Start each case at the complete `initRow` (row 0). For row `n >= 1`,
   `vectors[run][n-1]` names one edge in `edges`. An edge key uses its first
   occurrence. The old custody is the complete preceding row's `s`, including
   when the edge is shared. The seven `prefixes` expand the source helpers from
   ordinary initialization.
2. For each edge copy the preceding `s`, `initRow.inp` and `initRow.prior`.
   Apply `state`, `input` and `prior` respectively as dotted leaf replacements.
   For example, `loan.ticket` replaces that integer inside the copied `s.loan`.
   All omitted leaves retain their value in the respective copy. In particular,
   `inp` and `prior` reset every row. The reconstructed `prior` is the model's
   projection of old custody with `prior.lease` copied from the old `s.loan`.
   Read `result` and `effect` directly from the edge. No numeric value is a string.
3. `branch` names a specific arm inside production `step`. `chosen` contains
   the literal choices on that arm. `guards.enabled` records the conjuncts
   that admit the action. `guards.oldTests` records the decision operands
   evaluated at that cut, including values masked by an earlier refusal. At
   a mutant terminal row these are the corresponding control's arm, chooser
   values and guard tests. Use only the named mutation in that row.
4. Compare complete rows in ascending row index and use the 55
   `binding.comparisonOrder` paths from the supplied `models.json` H entry.
   This order visits `s`, `inp`, `prior`, `result`, then `effect`, following
   declared field order recursively. Compare strings case-sensitively and
   preserve exact integer and Boolean types. Compare the pair's complete
   inputs at every row. Mutation selection is separate metadata. Compare
   the complete prefix through the last true observation, then record first
   field divergence separately from the first false named predicate.
5. A disabled case expands its prefix the same way. Its `wouldConstruct`
   applies to `initRow.inp` to describe the typed operands at the attempted
   row. Stop at the failed enablement conjunct. The attempt produces no
   post-state row or trace. The separate enabled probe writes its refusal row.

## Production choices and definedness

Source lines 357–412 contain 24 syntactic `oneOf` sites. Each static domain
below is nonempty. In particular, every lease observation domain contains
an exact member, including the zero tuple when the source lease is absent.
The additional retired member of collect is available even when it is zero
or falls outside the single-field mismatch cases. A nonempty chooser alone
does not establish enablement. The row's old-custody guard and exact
operand guards in the table apply as well.

| Production arm | Chooser domain and directed member | Enablement and operand evidence |
| --- | --- | --- |
| start | `Set(1,2)` → 1. `startupInputs` → ready, serviceFailure. | Cold. Service startup failure stops without announcement. |
| submit/room | `routes` → status. `subjects` → U. `wakeInputs` → sent, hardFailure. | Live open socket. Uses `nextLease(old)`, old poll kind and room. Continuations choose the retained status/U. At high ticket 4, `nextLease` is zero and the ticket-exhausted refusal precedes lease comparison. The duplicate control reaches the occupied refusal with the otherwise fresh second ticket. |
| submit/lease | `leaseObservations(nextLease(old))` with fixed room and sent. | Live open socket. The old poll kind and selected route/subject accompany the observed lease. No directed edge needs this arm. |
| take | `leaseObservations(old.loan)` → the current loan. `schedules` → signal, poll. | Queued. Signal needs work notice. Hard wake failure leaves the poll arm enabled without notice. |
| accessSocket | `leaseObservations(old.loan)` → exact, or only generation changed in lateReturn. | Worker or returned. Returned enables the checked refusal. Worker custody with a wrong generation yields stale. |
| sendAttempt/lease | `leaseObservations(old.loan)` → exact. | Worker or returned. Fixed acquired/before. The owner, matching lease, live phase, cancellation and affected logout decide eligibility before the send. |
| sendAttempt/clock | `clocks` with exact lease and acquired lock. | Worker or returned. No directed edge needs this arm. |
| handback/exact | `returnKinds` → complete, body, writable. `wakeInputs` → sent, saturated, hardFailure. | Worker with old loan fixed. Stop, prior cancellation, hard wake or matching logout can replace the disposition with cancelled. |
| handback/mismatch | `mismatches` for `observedLease(old.loan, changedField)`, with complete and na. | Worker. No directed edge needs this arm. |
| collect | `leaseObservations(old.loan).union(Set(old.retired))` → exact loan or the retired tuple. `schedules` → signal, poll. | Returned or reactor with a retired lease. Signal needs return notice. In reuseGeneration the old retired tuple differs from the loan in both generation and ticket. After collection in lateReturn the retired tuple still enables the poll refusal. |
| cancelLoan | `leaseObservations(old.loan)` → exact. | Live with outstanding credit. Cancelling keeps the loan and credit through handback. |
| acceptLogout | `subjects` → U, V. `Set("acquired","busy")` → acquired. | Live. Acquired with no prior acceptance sets pending and records the subject. |
| stopWorker/cause | `Set("requested","fatalListener")` → requested, fatalListener. `wakeInputs` → sent. | Live. Lock is na. Credits determine cancellation. |
| stopWorker/ownerLoss | `Set("acquired","busy")`, `wakeInputs`. | Live. No directed edge needs this arm. |
| expireSocket | `clocks` → equal. | Open and live or joined. Equality is due, and the probe still refuses worker custody. |

`leaseObservations` on a nonzero tuple includes absence and exact plus probes
changing only incarnation, physical index, generation or ticket, with
physical index 2 and the respective alternate values. For the generation
probe on the first loan the actual tuple is `(1,1,2,1)` in
incarnation/index/generation/ticket order. For stale generation collection
the first loan `(1,1,1,1)` comes from the retired member, against current
`(1,1,2,2)`.

The deterministic arms open, apply logout, health, close, drain, join, release
and terminal require no chooser. Busy send uses the current loan, busy and
before. Full submit uses the exact next lease, old poll kind, full and na,
with status/U as the initial fallbacks. Fixed-head submit uses the exact
next lease, status/U, head, room and sent. The separate deterministic
`na` readiness arm and terminal have no directed use here. Close and
release each have a primitive and a checked probe. Under both disabled
prefixes the probe's outer guards hold, while the primitive's physical
close or free guard fails. The queued prefix holds an open socket and one
credit. The drained prefix has zero credits and no socket but has yet to
join.

## Directed expectations

| Nominal witness | Intermediate and final cuts |
| --- | --- |
| startFailure | Row 1 fails service startup before announce. Rows 2–4 drain, join and release. |
| parkReturn | Row 5 grants matching worker access. Rows 6–7 refuse a due expiry and reopening while parked. Row 8 hands back with one credit. Rows 9–10 collect and close. |
| bodyReturn | Rows 5–6 hand back and collect body work with route and subject retained. Row 7 refuses head readiness. Rows 8–9 admit and take ticket 2 for body. |
| writableReturn | Row 5 sends before handback. Rows 6–7 coalesce wake and resume writable. Rows 8–10 take ticket 2 and send again. Rows 11–20 hand back and collect tickets 2–4 with fresh loans and takes at 13–14 and 17–18. Row 21 refuses exhausted tickets with four still the high-water mark and no loan. |
| queueFull | Row 3 refuses with zero credit and unchanged high ticket. Row 4 admits the same first lease when room exists. |
| lateReturn | Row 5 refuses the generation-only stale access. Rows 6–7 cancel and refuse a send. Rows 8–9 hand back and collect the cancelled loan. Row 10 refuses the repeated completion. |
| reuseGeneration | Rows 6–11 collect, close, open at generation 2, and hand back the new loan. Row 12 refuses the delayed old completion. Rows 13–15 collect the new lease, expire at equality and refuse generation exhaustion. |
| logoutPriority | Row 5 sends first. Row 6 accepts matching logout before the next attempt. Row 7 requires logout first, row 8 applies it, row 9 refuses retired work and rows 10–11 convert the writable return to cancellation and collect. |
| healthBusy | Row 5 refuses busy protected work without losing the loan. Row 6 returns public health. Rows 7–8 show that pending logout for V leaves subject U's attempt enabled. |
| stopQueued | Row 4 stops and cancels the queued loan while retaining its credit. Rows 5–8 take, refuse send, hand back and collect. Rows 9–12 drain, join, close and release. |
| fatalDrain | Row 5 accepts matching logout. Row 6 stops with worker custody and pending logout. Row 7 applies logout, rows 8–9 return and collect and rows 10–13 drain, join, close and release. |
| wakeFailure | Row 3 reserves a credit despite a hard wake failure and stops with no work notice. Rows 4–6 recover via poll take, hard-failure handback and poll collect without notices. Rows 7–10 drain, join, close and release. |

The six controls end on enabled refusals. The full vector preserves each
intermediate row, including both send/logout orders and close/reuse before
versus after return. `protectedAttempt` is a model effect at the attempt cut.

| Mutation | First differing row and field | Control → mutant | First failed named predicate and prior true observation |
| --- | --- | --- | --- |
| afterReturn | 6, `result` | notWorker → accessed | Row 6 `afterReturnSafe`: workerAccess with prior owner returned. Row 5 was a handback to returned custody. |
| staleGeneration | 12, `s.owner` | returned → reactor | Row 12 `staleGenerationSafe`: collect uses retired generation 1/ticket 1 against generation 2/ticket 2. Row 11 returned the new loan while retaining the first retired tuple. |
| doubleLoan | 5, `s.owner` | worker → queued | Row 5 `doubleLoanSafe`: a second loan increases credits to two. Row 4 took the sole outstanding loan. |
| prematureClose | 4, `s.owner` | queued → vacant | Row 4 `prematureCloseSafe`: close with prior owner queued and credit one. Row 3 parked the open socket with one loan. |
| earlyFree | 4, `s.phase` | drained → done | Row 4 `earlyFreeSafe`: release from drained custody. Row 3 only drained cleanup. |
| skipLogout | 6, `result` | logoutFirst → sent | Row 6 `skipLogoutSafe`: protectedAttempt with a prior pending logout for the loan's subject. Row 5 queued that logout. |

## Historical byte reconciliation

The expectations were assembled from the reviewed position table and the
ordinary init, helper, control and mutation declarations. Historical
observations are recorded separately in `H.observations`.

- For each of the 18 nominal and six mutant runs, hash the retained file
  under `.raven/bch-nom3/` and compare with the corresponding
  `.riela/incoming/bch-nom3.json` receipt entry. Decode the ITF `states`
  array in order. Require contiguous zero-based `#meta.index` and the five
  declared variables. Remove only the row metadata, decode each
  `{"#bigint":"decimal"}` wrapper as an exact integer and descend through
  records without using their serialization order. H has no collection
  fields in these rows. Compare all 55 typed leaves per row using the supplied
  comparison order. All 24 hashes and all 225 decoded rows matched.
- The disabled transcript reports both named tests passing, and the receipt
  records final exit 0. Neither test has a directed ITF. The source identifies
  the attempted primitives and failed guards, and the expanded prefixes give
  their states.
- The six named historical refutation transcripts under `.riela/incoming`
  are separate from the directed ITF. Decode the numbered `[State n]`
  blocks, parse `Rec(key, value, ...)` as nested records and read their
  exact JSON-style strings, integers and Booleans. Compare the same 55
  fields per row with the directed mutant expectations. All six log hashes
  and 43 transcript rows matched. The receipts report seed 42, 20,000 samples
  and 60 steps with the exact invariant and guided step for each refutation.
- The incoming driver logs and receipts record historical execution.
  The complete supplemental-prefix execution log and the complete Veil
  engine log are absent from the incoming files. The inventory preserves
  the reported exit, paths and digests separately from the supplied logs.
  This audit used the directed ITF and named refutation transcripts.

No row or evidence mismatches remained in this reconciliation. The coordinator
owns evidence acceptance, current model/native correspondence, join replay,
standalone production mutations and installed gates. Other model outcomes
remain independent, including the recorded B Veil timeout with no verdict.
