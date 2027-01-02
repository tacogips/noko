# Desktop image approval channel after Q review

**Invariant.** At each use the presented value must agree with the independent
original for that exact occurrence. Equality supplies no right. Only the
live owner can authorize a start, promotion or single private disclosure.
A lost response preserves every possible effect and cannot restore a right.

At `30c406c3b` the [post-run record](native-integration-observations.md#approval-model-and-passive-consume-inventory-on-2027-01-01)
reports independent acceptance of Q's formal scope at `0e3b01315`,
including the 75 first differences. Keep that evidence under its original
keys. The passive B5 comparison still lacks all 13 observed sites
(`0x1fff`). W inventory still has no candidate. Neither supplies native
[L](desktop-image-link.md), authenticated transport or replay.

## Buildable after design review

Add independent files in `odin/desktopimage/native`, each with a sibling
`_darwin_test.odin` replacing `_darwin.odin`. All declarations package
private, Darwin only, using existing di, dd and local imports. Signatures
below omit bodies. Each slice depends only on existing code. No session
cursor, callback, clock read, engine dispatch, IO or exported constructor.
Inputs are immutable call borrows. Reject nil required pointers, invalid
arms and noncanonical inactive fields. Return empty values on error,
propagate codec errors, use Pin for unequal pins/bytes and Authority for
wrong scope. No allocation. Projection and Reply borrow immutable payloads.

### approval_open_binding_darwin.odin

```odin
Open_Original :: struct {
    channel, child: dd.ID,
    argv: []string,
    argv_digest, policy_pin: dd.Digest,
    grant: Engine_Grant,
    request_bytes, policy_bytes: string,
    stage: dd.Bundle,
    produced: Approval_Produced,
    verified: Approval_Verified,
    approval: Engine_Approval,
}
project_open2 :: proc(payload: string, actual: []string, dry_present: bool,
                      original: ^Open_Original) -> (Approval_Projection, dd.Error)
```

This is the value part of [admit2](desktop-image-evidence-binding.md#admission).
The host must already have parsed and decided before acquiring payload.
Recheck actual argc 8/6/6, nonempty NUL-free raw words including executable,
parse `actual[1:]`, require Read_Authority and compare every word with
registered argv. Recompute delivery SHA-256 over each following word plus
one NUL, compare registration and Open. Decode only
`approval_profile2_decode(Approval_Profile2_Open, payload)`. Compare
channel, child, entire G, exact R and Policy. Original carries no priors
for P, retained Produced only for V, separate retained Produced, Verified
and Approval for H. Check zeros, exact wire arm and H's nested Produced
including stamps against the separate original. Form a local Approval_Open
as in approval_profile2_fields with read-only byte views, no magic rewrite.
Call approval_project with parsed request digest, installed policy pin,
independently inspected stage, command and decision. Keep its grant, hash,
command and tool checks. Require approval_stage_matches against original.
Keep payload immutable through final use. Place the result at its final
address before approval_source_expected borrows argument slots for P.

Test valid P/V/H vectors and change argv[0] alone, word boundaries, empty
dry presence, profile, channel, caller, both self-consistent R and G,
installed policy alone, stage member, prior stamp, nested verification
nonce or decision. A matching Open with a missing live peer must still
fail at the earlier host boundary before Open.

### approval_exchange_binding_darwin.odin

```odin
Exchange_Original :: struct {
    channel, child: dd.ID,
    grant: Engine_Grant,
    sequence: u32,
    effect: di.Effect,
    opcode: Approval_Opcode,
}
Call_Difference :: struct { number, other: bool }
compare_call2 :: proc(payload: string, site: ^Exchange_Original,
                      body: ^Approval_Call) -> (Call_Difference, dd.Error)
compare_reply2 :: proc(payload: string, site: ^Exchange_Original,
                       sent: ^Approval_Call) -> (Approval_Reply, dd.Error)
```

Site comes from the demanded occurrence. Body is an independent full
expected Call with that header. Validate G and expected Call by nil
measure, check all header fields including G.nonce and sequence 1..65536.
For 2/3/4 require pre-grant .None and V/H, H, H respectively, compare
retained records. For 5 require exact G at 1/40/48 respectively. For 6
require empty body and current child interval 1..39/40..46/48..59.
For 7/8 require P at 18/27 and the independent dispatch or acceptance.
Decode Profile 2 Call. Compare sequence separately, then all remaining
fields including inactive zeros. Only .None error makes the two flags
defined. Malformed is a separate error, retain the raw frame and all
readable faults for L. No decision to service or fence here.

For Replies 130..137 validate the actual pending Call against site and
match decoded echoes and full G. Return the complete decoded Reply
(strings borrow payload). Compare status, primary, cleanup and now to
independent owner observations at the launcher and in paired tests.
The child has no second owner lookup. For 9 validate the sent inner
Terminal Call with approval_encode, never Profile 2 Call. Equality of a
negative Reply reports correspondence only. Test all four flag pairs,
0/1/65535/65536/65537, same nonce changed G, 8 vs 9 as effects,
cross-kind ID, wrong direction, wrong pending echo, negative and dropped
responses. Keep buffered and fresh differences separate until service.

### approval_time_binding_darwin.odin

```odin
Channel_Epoch :: distinct [16]u8
Channel_Time :: struct { epoch: Channel_Epoch, high: u64 }
Channel_Bracket :: struct { prior, before, owner, after: Channel_Time }
compare_bracket2 :: proc(epoch: Channel_Epoch, b: Channel_Bracket,
                         sample, deadline, overall: u64) -> dd.Error
```

Require one nonzero epoch throughout, sample equal to owner.high and the
[full inequalities](desktop-image-evidence-binding.md#clock-transfer)
including independent after < overall. Test ties, zero, each inversion,
epoch change despite increasing time, stale sample, both equal deadlines
at expiry and u64 extremes. This cannot advance history or establish
freshness.

### approval_terminal_binding_darwin.odin

```odin
compare_terminal2 :: proc(payload: []u8, expected: ^Approval_Terminal2_Expected,
                          header: ^Approval_Call,
                          evidence: ^Approval_Terminal2_Evidence) -> dd.Error
```

Use this comparison at the child against its frozen inputs and in paired
tests. It cannot give the remote service access to child-only observations.
Header is the entire independently expected B9 including Result. Require
current grant and both independently observed slot values (explicit zero
for absent), exact nonce, channel, child, sequence, effect and full Result.
For positive arms require issue_parent, producer grant and Produced,
also verifier grant and Verified for V/H. Check operation against arm,
current issuance against current G, H Approval against original review.
Use decode_terminal2 and approval_terminal2_matches, then compare **all**
slot fields in both directions and the independently captured arm by tag
and every field including tails. Never derive expectations from the
received Terminal. Child-side Result comes from approval_result_from_engine
with actual stamps. A remote field unavailable independently stays open.
Incomplete requires empty positive evidence and preserves actual partial
slots, errors and hints. Test nil expectations, omitted acceptance,
unchanged v1 with changed generation, invocation collision, stale P,
wrong arm, trailing bytes and a child Receipt.

## Discharge L before wiring

Extend the [Consume precedent](desktop-image-link.md#first-independent-inventory-one-consume-family)
in separate test-only `approval_link_{open,exchange,terminal,finish}_darwin_test.odin`
families. Freeze typed literal plans before execution, with L Address,
Projection, Origin, Offer and Side per operand. Use Link_Target for Q
scalars, di.Row for E and the existing external W Row reader in its own
package. Keep distinct typed original, presented, remote observation and
before/after records, raw bytes and faults. Independent byte writers and
filesystem readers supply fixtures. Never use the tested codec to generate
its oracle. Preserve missing vs witnessed absence. Start with Issue through
Open, B5 exact/gap/other/both and first post, then every validation,
submission, terminal, retention and finish cut. No fabricated site coverage.

For example, add this test-only first-post fixture alongside Link_Target.
Use separate immutable literal storage for each endpoint and expected
encoding. Capture actual results elsewhere.

```odin
Post_Case :: struct {
    rows: [3]Link_Target,
    site: Exchange_Original,
    pending: Approval_Call,
    owner: Approval_Reply,
    send, service_read, service_write, delivery: string,
    clock: Channel_Bracket,
}
```

After an independently witnessed successful P burn at sequence 1, demand
Current at effect 1, sequence 2 (pcs 16–18). Substitute effect 2 only on
delivery, then change the owner and delivered G together against retained
G. Require no advance in either case. A failed B5 gap prefix cannot seed
this fixture. Split missing delivery from a present empty frame via Side.

* **Concrete to model.** From empty storage join actual events by position,
  check previous after against next before. Apply the [residual dictionary](desktop-image-evidence-binding.md#proposed-residual-partition-for-link-l)
  at the consuming instruction, preserving simultaneous defects, both Facts,
  old/new writes, loss and untouched cells. Check actual enabled edge,
  selectors, demand, rights, delta, stop and delivery in each component,
  holding the others fixed only where justified. Repeat for each isolated
  deletion. Two substitutions within one bit must still veto if one remains.
* **Model to concrete.** From the same reachable prefix construct operands
  by copying retained originals or independently varying each applicable
  field, side, absence, alias and combination. Exercise both attempts,
  four contenders, both ID orders and equal-v1 unequal-full pairs.
  Re-encode every scalar, copy source and pointwise arm, require the same
  next prefix. Preserve refusal-only probes separately. Reject lost,
  duplicated or reordered occurrences. A hidden comparison, missing
  inverse or distinguishable grouped guard leaves that family open.

Resolve these specific obstructions before claiming either direction.

1. Use [actual callback counts](desktop-image-link.md#ordered-engine-word).
   455 child currents alone need 1365 cuts. Supply longer directed joined
   witnesses from init without altering the 1024-step corpus. Check
   extraCalls eligibility, exact fill and integer clock lift at every row
   under [all limits](desktop-image-link.md#open-limits-and-acceptance).
   No rank between adjacent integers, capacity beyond 65536 or implicit
   insertion into a retained trace.
2. Prove consistent whole-history renaming for engine_prefix A and fixed
   App A/DMG B or leave other journeys open. Compare exact engine_stop
   tuples at unknown 18, occupied 57 and pre-move cleanup loss with E
   choices 1/12/13. Missing ID/keychain, destination binding or move
   cannot be filled in. Retain pre-cleanup and returned rows. Require
   reviewed E correspondence or an additive formal treatment of genuinely
   missing transitions before reliance.
3. Generic current carries no purpose, W pair or atomic start barrier.
   Require a reviewed private call-site binding of occurrence, subject,
   purpose and return address. Show actual W post before SOURCE at 8
   despite later parent sync, work create/remove around tools, one shared
   Move and separate 58/59. Check late cancellation including W 0293 and
   repeated containment against Q's one-shot arm. Keep [bounded IO](desktop-image-bounded-reads.md#refinement-and-acceptance-still-required)
   open through partial frames, offsets, hash suffixes, retries, counters,
   interrupted sync and poll replacement. Exhibit the exact sequential
   word and reacquisition or stop. Never hide a nested start as a poll.

Static comparisons need ordinary tests. For genuinely unmatched retained
control, independent starts, delivery or persistence require reviewed
Quint invariants, simulation, exhaustive safety, directed success/loss,
isolated refutations and separate production replay before reliance.
Only a new exact algorithm needs a reviewed Lean theorem and proof before
code. Preserve all existing models and gates.

## Route to the production adapter, still blocked

Require independent review of the host schema, profile, field dictionary
and L, discharge above, the independent IO gate and real owner evidence
before stateful wiring. Separate implementation evidence from deployment.

* **Launch.** The external owner must supply installed trust, full facility
  types, bilateral process/generation and endpoint authentication, correlated
  lookup, raw epoch, live cancellation barriers through start and disclosure,
  serialized durable compare/write/confirm, permanent exclusions and
  nonrollback across restart. None can be inferred from a socket pair.
  Only then implement the [Answer2 host contract](desktop-image-evidence-binding.md#authenticated-host-value-layout)
  in native `approval_host_darwin.odin` with its original bounds, independent
  baseline, prior registrations, snapshots and P chain through clean Retain.
  Use the [foreground launcher plan](desktop-image-approval.md#form-the-request-under-one-lease)
  in `odin/cmd/noko-desktop-image/release_launcher.py` with a private
  in-process Odin bridge. One outer guard over OfflineRun and locked P.
  Keep delivery build/stage/inspect separate, bind exact spawn and FD map
  before childAnswer. Test mapping collisions, wrong interpreter imports,
  forwarded endpoints, lost lease and surviving descendants.
* **Child.** Native `approval_channel_darwin.odin` composes child_answer2,
  admit2 and existing Engine_Input/Engine_Effects under one stable owner.
  Enforce one outstanding exchange, separate service, commit, confirmation
  and delivery, validations in order, burn once then post only. Bind fresh
  pre/spend/observe/post and bounded polls at actual sites. Require both
  locked source reads against local.baseline_matches, copy from the second.
  Keep dispatch, renewal, spawn, both interpretations, acceptance and
  measurement distinct at 18/27. Preserve uncertainty on loss, no retry.
  Freeze one B9, require matching Reply, half-close and both EOFs.
  Promote only after independent clean closure and confirmed Retain.
* **Command.** Dedicated `main_darwin.odin` and `output_darwin.odin` remain
  missing. Parse before IO, malformed exits 2. Decide on dry presence even
  empty, denied help silent, help success only after checked write.
  Read_Authority alone may ask. Deny unavailable owner before Open.
  Explicitly map actual status, last completed effect, observations and
  late vetoes into di.project_image_command_output. No argv fallback.
  Enforce one bounded line on clean operation, empty stderr, no second
  write attempt after output failure. Pass actual errors and completion
  to di.image_command_exit_status. Test poisoned FDs, direct invocation,
  short IO, EPIPE, close failure and malformed or duplicate output.
* **Finish.** Require independent review at 47. Native
  `launcher_finish_darwin.odin` calls engine_finish with original H input
  and retained Moved. Engine_Launcher validates Moved, brackets waited,
  reinspect and reserve_receipt with six launcher currents, never FD 5.
  Compare actual wait with registered child and nonce, fresh four-file
  reads with frozen Durable and P. Reserve irrevocably before final
  current. Require Complete, Received, exact Receipt and stamps, cleanup,
  confirmed Decision, arm, private disclosure and recipient observation
  separately. Test post-wait drift, loss either side of reservation,
  failed final current and partial exposure. Withhold on doubt, never
  reissue. No publication or installation authority.

Apply [ownership rules](desktop-image-evidence-binding.md#loss-and-ownership)
through finish. Clone escaping borrows with one saved allocator, move and
clear, join before freeing, check sync and close, destroy each source once.
Keep bridge context and widths checked. No reverse imports or test hooks.

Coordinator retains [all acceptance gates](desktop-image-link.md#open-limits-and-acceptance)
and [independent replays](desktop-image-approval-protocol.md#separate-current-consumer-gates).
Use isolated synthetic codec vectors and fixture-only journeys, paired
`tests/desktop_image/approval.py` with observed outputs passed across
boundaries, independent readers and no scripted success. Require scoped
vets, dependency and importer checks, fatal-memory and sanitizer runs,
allocation and IO faults, safety, modes, mutations, custody, dry goldens
and A/B journeys. Preserve original evidence and minimized failures,
complete log paths, final exits and independent review of the exact
revision. Full suite at final integration. No checks ran for this design.
All live operator, signing, submission, release and downstream gates remain open.
