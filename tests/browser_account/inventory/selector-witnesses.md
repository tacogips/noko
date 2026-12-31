# S selector witness inventory

The final `S` member in [adversarial.json](adversarial.json) expands 14 ordinary
scenarios, eight matched ordinary controls, two disabled attempts and eight
directed mutants from ordinary init. Its scope is the pinned
[Selector](../../../odin/localweb/account_selector.qnt) and its
[pure import](../../../odin/localweb/account_predicates.qnt). The normative
inputs are the [reviewed freeze design](../proofs/binding/remaining.md#freeze-expectations-separately-from-observations),
[immutable witness table](../../../docs/migration/browser-ceremony-models.md#immutable-witnesses-and-controls)
and [browser session contract](../../../docs/migration/browser-account-session.md#b-complete-the-browser-ceremony).
These are review inputs for the future ceremony manifest.

## Mechanical decoding

1. Start every run at a deep copy of `S.initRow`. For row `i ≥ 1`, look up
   `S.vectors[run][i-1]` in `S.edges`. For a disabled attempt use
   `S.disabled[run].prefix` in place of the vector. Edge keys name their
   first authored occurrence. Reuse does not add a row or change the old state.
2. The old world is the preceding expanded row's `s`. Deep copy it for
   the next `s` and replace the leaves in `edge.state`. Separately deep
   copy `initRow.inp` and `initRow.out` and apply `edge.input` and
   `edge.output`, respectively. Split each map key on dots and replace
   the typed leaf at that path. A field omitted from `state` retains
   its old-world value. An omitted input or output field resets to its
   init value. Each edge states the new result and effect explicitly.
   In particular, a cleared slot may reset several world leaves, and a
   retired send has an explicit offered lease even with an idle world slot.
3. Use `arm` and `chosen` for the production witness, `guards` for
   old-state facts and the decisive condition, and the expanded `inp`
   for the logged operands. Expand a used fixture to its 14 typed
   `S.heads[fixture]` fields. The frame and regular send carry the fixture
   from the preceding world slot. For the retired send the logged
   fixture is `na`. The source's total `headOf("na")` returns
   `navigationHead`. Derived heads and chooser data sit outside the
   47-field row comparison. The mutant edge records the control arm and
   guard facts with the single call-level override in `mutation`.
4. Compare every leaf from row 0 in the exact `S.selector.comparisonOrder`
   from the model inventory. This is `s, inp, out` with recursive
   declaration order within each record. ITF object-key order has no role.
   For retained ITF, consume `states` in array order, match each
   `#meta.index` with its zero-based position, omit that row metadata,
   and decode each `{"#bigint":"decimal"}` to a signed exact integer.
   Keep booleans and strings at their literal types. Compare the
   resulting three records leaf by leaf. The named refutation logs
   encode each `[State n]` with three nested `Rec("field", value, ...)`
   assignments. Decode record fields by name and decimal literals as
   exact integers, then compare those rows against the retained mutant
   in the same order.
5. The first differing row is the earliest row with an unequal leaf.
   `firstDivergence.orderedDifferences` gives every unequal leaf in
   comparator order on that row. `firstViolation` separately records
   the first false evaluation of the named predicate and the preceding
   true observation. Control and mutant record identical `inp` at
   every row. The operation's call-level mutation selector accounts
   for the sole operand difference and is absent from the ITF row.

## Production chooser and guard witnesses

The 22 syntactic chooser sites in `step` (lines 513–568) are covered
below. Membership examples here cover source expression definedness.
Each ordinary edge in the JSON gives the actual chosen member. The
model inventory records the full expanded head domain.

| Arm and chooser source lines | Domain with a member | Old-state guard and operands |
| --- | --- | --- |
| launch mount, preflight, bind at 515–520 | public_only/ceremony/incomplete (ceremony), existing/absent/home_initially_absent (existing), exact/listen_error (exact) | mount, preflight, bind respectively. Parse uses fixed valid at cli. An incomplete mount or failed bind ends before election. |
| launch elect, publish at 521–524 | inc_a/inc_b/control_busy (inc_a), commit/lock_error/write_error (commit) | elect or publish respectively. At publish, matching pins, absent publication and commit admit success. A competitor publication is preserved and pin loss takes precedence. |
| launch worker, announce at 525–528 | started/failed (started), sent/write_error (sent) | Both at announce. Worker needs ceremony and off. Announce needs public-only or running worker, then current owner for readiness. |
| ownerChange replace, pins at 531 and 534 | replaced/removed (replaced), pinFaults (match) | Owner phase in publish/announce/live/join/drain/close/withdraw. Replace needs ours/replaced/removed. Pins maps the selected member through pinClass. Fixed restore needs replaced/removed. Fixed compete needs absent at publish/join/drain/withdraw. Fixed competitor_gone needs foreign at publish/join/drain/close/withdraw. |
| observe owner at 536–538 | poll/control (poll), checked/busy (checked) | Live. Pin mismatch is immediately visible. Publication and ownership are checked when the lock is checked. Busy with matching pins retains the slot for poll/control. |
| observe slot at 539–540 | route_lock/frame_lock/send_lock (route_lock) | Live and idle/framing/sending respectively. Lock is fixed busy. Frame or send lock busy clears the slot if pin loss did not already do so. |
| route at 541–542 | headFixtures (local_paste), the explicit fixture set union postRoutes and deniedRoutes | Idle slot at elect/publish/announce/live. Non-live returns not_ready. In live, owner loss precedes head selection. Protected allocation requires one of the two serials to remain available. |
| frame at 543–544 | frameInputs (complete_zero) | Live and framing. The old slot supplies fixture and route. Owner loss precedes framing or body result. |
| publicWrite at 545–546 | sendPublic (complete) | Live and sending. Public route uses checked lock and na age, release and lease class. The logged offer is noLease even though the public slot carries a route tag and incarnation. |
| checkedWrite at 547–548 | sendProtected (eintr) | Live, sending and protected for these checked/before/ok/exact operands. The old slot supplies the offered lease. |
| send:release at 549–550 | complete/partial/eintr/eagain (complete) | Live, sending and protected. Fixed checked/before/failed/exact. The completed write can emit bytes before release fails. |
| send:age at 551–552 | equal/after/clock_failure (equal) | Live, sending and protected. Fixed complete/checked/ok/exact. With owner and lease current, equality and after time out, and clock_failure propagates. |
| send:lease at 553–554 | leaseClasses minus exact (wrong_ticket) | Live, sending and protected. Fixed complete/checked/before/ok. Missing and uncertain use noLease. Other members change the indicated offered identity component. |
| fixed busy send at 555 | No chooser. complete/busy/before/ok/exact | Live, sending and protected. A pin fault still wins over busy. |
| lateWrite at 556–558 | inc_a/inc_b (inc_a), 1/2 (1) | Join, idle slot, lost, publication ours, issued positive. Build the retired localhost lease from the two choices. Production passes false for ignoreLoss and records an enabled refusal. |
| shutdown withdraw at 563–564 | checked/lock_error/unlink_error (checked) | Withdraw. Remove only ours with usable cleanup pin and no failing selected operation. Record the prior publication. Fixed stop uses announce/live, join uses join, drain uses drain, close_control uses close, and release uses release. Terminal stutters at done and rewrites the observations without effects. |

All domains are finite. `headOf`, `pinClass`, `offer` and route-effect
selection have total fallbacks. The lease exclusion still contains
wrong_ticket. `otherSerial` returns 2 for 1 and 1 otherwise. The
protected route candidate uses old issued plus one, but the allocation
guard returns identity_exhausted at 2. Public tags use zero serial.
No chooser depends on indexing an empty collection or on selecting an
element from the old slot. A disabled attempt can evaluate well-formed
operands before its phase, slot or operand guard rejects the action.
Init assigns the literal cold world, input and output in row 0. Each enabled
edge goes through record and assigns the world, input and output once.
Record takes priorLost from the old world. Publish and withdraw record the
previous publication, and regular send records the old slot. A late write
has no retained prior slot in its output. Inspect these facts before inferring
a frame or a byte effect from the final idle slot. The historical evidence
does not cover all disabled alternatives or pre-bound engine evaluation.

## Ordinary paths and disabled attempts

The shared launch prefix is parse, mount, read-only preflight, exact bind,
election and publish. Ceremony startup then starts the worker before
announce. Public-only announces with the worker off. The election and
publish edges distinguish absent publication from ours. All ordinary rows
start at init and each later row uses a production arm from the preceding
valuation.

| Run stem | Intermediate expectations and reachable observations |
| --- | --- |
| numericPublic | Public-only refuses localhost at row 8. Health rejects HEAD and an announced body before GET, then completes with no protected handoff. Numeric same-origin reload queues an empty chunked frame, sends a prefix and completes. Neither public route allocates a protected identity. |
| localPaste | Localhost address-bar selection allocates lease 1 and frames complete_zero. EINTR leaves the sending slot with zero progress. Checked completion emits localhost bytes and clears the slot. |
| localReload | Same-origin reload admits an empty chunked frame. After a prefix, replacement and busy control preserve the slot and leave loss unlatched. Restoration then permits EAGAIN and a successful continuation of lease 1. A separate request gets lease 2. Ticket 1 on that request is stale and leaves lease 2 intact. Equality on the exact lease then times out and a fresh selection is refused on exhaustion. |
| crossSite | Cross-site navigation and cross-site lifecycle fetch are both enabled refusals with the slot idle. |
| badOrigin | Foreign and repeated navigation Origins refuse. Status rejects foreign Origin. POST rejects absent and foreign Origin. |
| aliasHead | Host alias, escaped and queried roots, escaped and queried lifecycle targets, Authorization and X-Riela metadata all refuse. |
| missingFetch | Missing site, mode and destination plus repeated mode and destination refuse. Exact status with absent Cookie reaches the head, frames zero body, hands off the status lease and emits lifecycle bytes. |
| duplicateCookie | Repeated fields, repeated names, malformed syntax, quoting and nonzero spare bits each refuse. Valid Cookie reaches status and handoff. A complete syscall with failed release emits full progress, reports release_failed and clears the slot. |
| statusBody | Announced room, chunking and surplus refuse at status head. Exact status Origin can reach framing, where actual surplus clears the slot and gives no handoff. POST rejects over-cap and admits exact-cap JSON for register_finish before sending. |
| loginDevice | Device route refuses. Two exact login_options heads independently reach framing. Both a present deviceID and a null deviceID refuse without handoff. |
| workerFailed | Published ceremony fails worker startup before readiness. Join reports no worker, then drain, close_control, checked withdrawal and listener release complete with exit_1 and absent publication. |
| localLost | Removal before the first protected write remains unobserved until that checked send. It latches loss without bytes and clears the slot. Join precedes drain and teardown, which leaves the removed publication intact. |
| restoredLost | A prefix is actually emitted at row 11. Replacement, checked poll and restore lead to join with latched loss and an idle slot. The late write at row 15 records authority_lost with no bytes despite the original exact lease and restored publication. Join then precedes teardown. |
| closedReads | A login_finish lifecycle frame and response occur before the account-instance, environment, other account, anonymous-read and GraphQL refusals. Lifecycle bytes convey no instance dispatch. |

The replacement race is represented on both sides of the observation cut.
Busy control followed by restore in localReload precedes any checked loss
and allows continuation. Checked poll before restore in restoredLost makes
loss permanent and the retired continuation fails. localLost covers the
checked loss before the first byte as well. Busy alone changes neither
authority nor progress on the owner-observation arm.

Both disabled paths expand browserLive through its ready row 8 and end
there with an idle slot. The attempts would be at row 9. frameIdle selects
complete_zero and fails the framing-slot guard. sendIdle selects complete
through checkedWrite and fails the sending-slot guard. With the idle route
tag it also cannot meet the public arm's na age, release and lease class
requirements. Both are expected `.fail()` attempts with no post row and
no ITF. The historical disabled log names both cases, and the supplied
directed trace directories contain exactly the nominal and mutant paths.

## First differing leaf and first forbidden observation

All predecessors reach ordinary model states. For each mutation the named
predicate is true up to the preceding row, true in the terminal control and
false at the specified mutant observation. The invariant list in source
order is numericAliasSafe, unelectedSafe, foreignOriginSafe, fetchBypassSafe,
ambiguousCookieSafe, deviceNullSafe, readFallbackSafe, lostRestoreSafe,
selectionSafe, publicationSafe and ownerSafe. The first eight named controls
target their individual clauses. Multiple clauses may reject the same mutant.

| Mutation | Row and earliest differing field | First named violation |
| --- | --- | --- |
| numericAlias | 9, `s.issued` 0 → 1 | Numeric Host leads to localhost document selection. |
| unelected | 5, `s.issued` 0 → 1 | Bound at elect with control unheld and incarnation na, yet selects localhost document. |
| foreignOrigin | 9, `s.issued` 0 → 1 | Foreign Origin leads to localhost document selection. |
| fetchBypass | 9, `s.issued` 0 → 1 | Absent site reaches a lifecycle head. |
| ambiguousCookie | 9, `s.issued` 0 → 1 | Repeated Cookie fields reach a lifecycle head. |
| deviceNull | 10, `s.slot.stage` idle → sending | A null deviceID yields a login_options handoff. The serial was already issued in the common head row. |
| readFallback | 9, `out.result` route_refused → read_dispatched | The outcome reports instance dispatch. The world and input agree. |
| lostRestore | 15, `out.result` authority_lost → complete | A localhost byte effect occurs with old and current loss true. The stale attempt leaves the world idle in both rows. |

## Historical evidence and limits

The expected rows were authored from the review contract and model cases,
then compared with retained evidence. All 30 directed ITF byte digests
matched the `bcs-nom2.json` ledger. Their 395 rows, including each init,
matched the 47-field expansions. All eight supplied named refutation
transcripts matched their ledger digests and the directed mutant rows.
The distinct `bcs-nom2-*.log` transcripts and
`bcs-nom2.log` driver transcript are under `.riela/incoming`.
The ledger records final exits, including the empty successful check
transcript and a separate 1,000-path simulation receipt. Simulation rows
were outside this comparison. The earlier zero-trace Selector check
failure on other source bytes remains recorded separately.

The historical Selector Veil summary reports 73,066 states and exit zero
in 98.321 seconds. Its original individual engine log is absent from
the supplied packet. The driver excerpt and summary remain historical
observations pending complete log reconciliation. Binding's independent
180-second no verdict remains open. Native correspondence, joined replay,
production mutation runs, formal execution and final acceptance belong to
the coordinator under the existing gates.
