# Desktop image approval exchange proof

**Invariant.** After initialization and every labelled edge, all positive
decisions, forward starts and disclosures for the protected request lineage
belong to one exclusive owner history. Each operation has one issued binding,
at most one durable burn and at most one outstanding exchange. Every forward
start spends fresh permission for exactly that actor, operation and effect.
Neither a committed write nor a delivered acknowledgement alone proves a
start or a successful observation. Each submission kind has at most one
dispatch and start. At most one private receipt can cross the release
boundary, for the exact irrevocable reservation, after an entirely certain
prefix. Loss never restores authority. A failure after disclosure cannot
erase the disclosure. Refusals and recovery preserve all evidence and
exclude further progress on the affected journey.

This is a design against e8fb43cb957f479d0afb4bb6c2420f9d88f0fd0b for
[the formal boundary](desktop-image-approval.md#implementation-cuts-and-evidence-still-required).
The proposed next formal increment is one separate self-contained Quint source,
proposed as `specs/desktopimageapproval.qnt`. No adapter, local arbiter,
proof result, host trust or release is supplied here. Keep the reviewed
[records and transport](desktop-image-approval.md), [metadata custody](desktop-image-metadata.md)
and [engine proof](desktop-release-image.md) unchanged.

**Revision status.** Design only. The product argument below replaces
the repeated engine prefix in the exchange search. The control inventory
and replay contract are acceptance requirements. The finite encoding below is proposed for review. No compilation,
control reachability, native refinement or host evidence is assumed.
Independent review is required before writing the model.

## What the owner must establish

Model one protected release slot under contention from the start of issue
through permanent closure. The owner serializes compare-and-commit under the
exclusive host, run and release-parent lease. Compare again at commit even
when two callers read the same free slot. The linearization point leaves
exactly the old or the new durable image. Availability, knowledge of the
outcome and delivery are separate. If storage is ambiguous, fence both
possibilities. There is no automatic reconciliation. Require independent
host evidence for this serialization, durable non-rollback across power
loss, permanent global ID exclusion, truthful clocks, authenticated
bidirectional instance and endpoint binding, cancellation barriers and
exclusive control through actual starts and disclosure. A socket peer PID,
a process-local flag or a successful model supplies none of these.

| Independent source | Supplied facts and required cross-check |
| --- | --- |
| External owner | Authenticated operator, launcher instance, fixed entry and imports, approved code, export, pinned policy, lease, roots, epoch, original inspected stage, exact R and hash, issued G and argv hash, authorized principal, child generation, endpoint and channel registration. Compare the entire immutable entry, including operation-specific zero fields, Release, network bits and deadlines. |
| Child and transport | Actual argv, independent owner confirmation, inherited endpoint, running peer, held and named roots, bytes of Open, Call and Reply including echoes, local clock bracket, EOF and errors. Compare both directions, including the owner-supplied pin. Connecting or repeating a correct body gives no rights. |
| Engine and observers | Actual boundary, held input, invocation, execution, measurements, parsed hint, interpreted acceptance, original creation stamps, sets and Result. Compare against separate retained dispatches, receipts and clean issuances. Never reconstruct owner evidence from nested child fields. A child step number proves no observation. |
| Independent verifier and reviewer | Fresh verifier process, same candidate, both submissions, stamps, mounted comparison and detach. Different authenticated reviewer from Produce caller, live decision bound to request, manifest, attempt, asset, final length and digest, destination parent and leaf, decision ID and retained Verify nonce. Recheck throughout Handoff. |
| Launcher and owner after child | Original Handoff input and retained Moved, independently observed wait and streams, actual child and nonce, fresh destination records under held parent and original pins, cleanup, owner reservation and release decision. Child success, stdout, a matching name or a stored reservation cannot supply these. |

Keep the owner's protected evidence outside all mutable input trees. No
live operation without that facility. In particular require a host argument
that a revoke ordered before a start prevents that start. Polling, even
immediately beforehand, leaves a gap. If the start races without a defined
order, classify as possible effect and stop. No guarantee of eventual
delivery or fairness follows from safety.

## Exact composition and scope of the proof

Keep two ordinary exhaustive searches. E is the unchanged
[desktopimage](../../specs/desktopimage.qnt) with its entire alphabet,
state and properties. Q is the proposed exchange machine. Their product
retains both states, the full boundary label and both event streams.
No third scheduler chooses which safety checks apply. Q accepts arbitrary
boundary demands including premature and repeated demands. E supplies the
actual frontier for an engine invocation. Never let a claimant set it.

| E requested ID | Q port in clean itinerary order | Extra cuts |
| --- | --- | --- |
| 1 | PG | Consume and post |
| 2–17 | P0+ | Ordinary |
| 18 | App | Dispatch through measurement |
| 19–26 | P1+ | Ordinary |
| 27 | DMG | Independent dispatch through measurement |
| 28–38 | P2+ | Ordinary |
| 39 | Close | Physical candidate close and P terminal |
| 40 | VG | Consume and post |
| 41–45 | V+ | Ordinary |
| 46 | Reopen | Candidate observation and V terminal |
| 47 | Review | External decision, no child Call |
| 48 | HG | Consume and post |
| 49–56 | H+ | Ordinary |
| 57, 58, 59 | Move, Sync, Durable | Three physical cuts then H terminal |
| 60, 61, 62 | Wait, Inspect, Reserve | Launcher session, then finish and release |

Plus means one or more repetitions of one shared ordinary transition
template in that interval. After each successful post, Q offers stay
for **another** effect or advance to the next port. Reset permission,
flight and local observations at each boundary. Polling and internal
subactions stay within the **same** effect. The product takes stay
exactly for a successor inside the interval, advance exactly at its end.
Thus clean multiplicities are 16, 8, 11, 5 and 8 respectively. There
are 14 singleton effects and 48 ordinary effects. Each ordinary effect
still has all current, start, outcome, physical and stop alternatives.
Attach, observe and detach at 33–35, 43–45 and 51–53 retain separate
mount risks. Network, keychain, subject, internal work and physical
write requirements travel on the demand, never inferred from the port.

### Product rule and proof

Use labels (journey, operation, generation, exact requested ID, actual
ID, subaction, occurrence, inputs, outputs). Keep E's full five fields
including every nested field. Keep Q's full row below. Compose by natural
join on equal shared values, retaining nonshared columns. On private
edges the other state is unchanged without inventing an ITF row.
Initialize both, begin E on the selected attempt before its first
boundary. Hold E at requested during exchanges. A successful completion
joins one accepted E complete for that exact request to one Q advance
(including stay above), after the last required observation and post.
Join 47 to confirmed review, not its later local reconstruction in
engine_handoff. Join 62 to engine receipt completion after final current,
never to reservation or disclosure. New process prefix reconstruction
must equal retained history under the engine's evidence naming convention.
E consumed counts successful grants only. Q records earlier durable burns.
Likewise distinguish actual rename from E confirmed moves, and E Received
from Q private exposure.

For a failed invocation join the actual unsuccessful E completion or
external interruption where represented, preserving invoked versus
uninvoked, exact reason, cut, custody, reconciliation, cleanup and
containment. A private veto between boundaries may simply freeze E
forever. No further successful join after a Q stop. E-only challenges,
refused late completions, restart, observe and containment retain their
own results and confer no Q rights. Never force a synthetic E success
to let Q report an error. Preserve independent challenges in both
standalone searches, even when the product cannot synchronize them.

Projection maps the exact expected ID to the table port and compares
**before** erasing numbers. Classify actual ID against expected as none,
equal, previous, older, next, later or invalid, including unequal IDs
in the same interval. Apply this independently to demand, token, pending,
frame and echo against their retained origins. Keep pairwise comparisons
for two presented values. A token is minted only for the current origin,
overwritten on renewal and cleared on every change of origin, even stay.
The link obligation L is exact correspondence of these comparisons,
occurrences, identities, payloads, observations, current purposes and
results, plus the join conditions above. Test a same-port substitution
both ways and a stale token on stay. A port match cannot discharge L.

Proof for this defined product follows by induction on its finite prefixes.

1. At init both histories are empty. On a private step erasing the other
   coordinate gives exactly its previous prefix. On a shared step both
   component steps exist by the join rule. Thus deleting private stutters
   yields ordinary reachable prefixes, without requiring either engine
   to simulate the other's nondeterminism.
2. At an accepted E completion orderedPrefix and the ordinary complete
   rule give last = old count + 1. The table partitions 1 through 62.
   For each interior successor its port is unchanged, for each endpoint
   it is the following port or done. Induction therefore gives exactly
   the listed repetitions. Conversely every such exact itinerary factors
   by choosing stay on the interior and advance at endpoints. Extra checks
   and interrupted prefixes require no completion. Equality with retained
   origins is preserved because matching copies preserve identity and any
   change of origin destroys usability before the next start. Hence an
   unequal request cannot gain permission by sharing a port.
3. Every start, write and exposure has a Q edge, including those with no
   E advance. Q safe supplies exclusivity, freshness and prefix certainty.
   L substitutes the exact E identity for each relative match. Every
   completed milestone has an E edge, so E safe supplies ordering, nested
   evidence and publication properties. Their conjunction with L implies
   the stated invariant for every product prefix. This is a safety
   implication, not a proof that an intersection is nonempty. Require
   constructive success and negative joins below.

This argument does **not** prove L for native code or exhaustive
equivalence to arbitrary real inputs. E step samples a restricted alphabet
(see liveInput and matchingInput). For example an unknown submission with
no parsed ID need not equal its sampled unknown with a fixture ID.
engine_stop can replace an intermediate stop with Lost_Acknowledgement
on cleanup failure. Never map distinct reconciliation IDs or cleanup rows
to one E witness. For each unmatched result retain the entire native row
and Q cut, require a separate reviewed refinement argument for all such
inputs or leave that link open. Even directed E actions need a step
membership argument to claim exhaustive coverage. No engine edits,
converted traces or assumption that two passing checks prove L.

## Finite machine and observations

Use one ordinary init and step in Q. Start empty, no connection, no approval,
no pending work, no permission, no receipt. The logical row has fixed products for
the durable ledger, live session, outstanding message, engine frontier,
external effects, launcher, and audit. Record op (initially `init`), full
typed input, disposition, emitted request or reply, requested next boundary
and actual observations on every row, including refused and unchanged
rows. No trace list in state. Keep history by irreversible slot transitions,
first stop frontier, saturating event counts 0, 1, many and a small
pre-edge audit of the touched slot, pending identity, liveness, permission
and frontier. Count actual writes, starts, deliveries and disclosures even
on an erroneous repeated assignment of identical bytes. Never use the
audit as an enabling condition.

* Two distinct proposals A and B contend for the same protected resource
  with distinct immutable requests and attempts. Two independent peer
  families X and Y can present either proposal. Give each operation its
  own fresh process instance, channel and nonce within a family. Keep
  launcher and child roles distinct. Enumerate all four first winners.
  Allow both proposals to be pending before selection, both commit orders,
  same-attempt rival, same-peer other attempt and crossed contenders.
  Retain the loser as a source of later traffic, including a second request
  for the winning reservation. A rejected independent contender gets a
  refusal without touching the winner. A bad frame on the winning stream
  fences it. Keep this distinction in the event and reply.
* Use finite atoms for absent, each real binding, old generation and
  unrelated values. Assign distinct atoms to the two held inputs, final
  image, invocation IDs, submission IDs, destination, sets and decisions.
  Inputs select actual values, including absent, swapped, stale, equal to
  another slot and fresh alternatives. Draw sender independently of claimed
  child and attempt, presented grant independently of retained grant,
  returned proof independently of submitted bytes, and wait independently
  of terminal. Allow either ordering of the two distinct submission IDs.
  Preserve old nonces across all three operations and attempt replay after
  restart. Include a collision with a pre-existing retired ID at first issue.
* At each event choose its operands from the relevant finite domain.
  Include competing valid and invalid operations even when progress is
  impossible. Independently choose owner availability, authorization,
  local observation, delivery and fault at the edge where each is sampled.
  Do not choose a single scenario or a Boolean saying the guard passed.
  Use typed alternatives for comparisons with the same consequence, such
  as which exact echoed field differs. Partition multiple discrepancies by
  first failing comparison only when disposition, writes and all subsequent
  rights coincide. Preserve simultaneous primary and cleanup errors, hint
  with denial, successful observation with lost reply, stale peer with
  matching bytes and valid owner with wrong local clock. Retain separately
  visible combinations. Require a reviewed partition table before coding.
* Keep exact effect IDs 1–62 in the product, including review 47,
  grants 1/40/48,
  submissions 18/27, move 57, sync 58 and reopen 59. Other engine effects
  share a parameterized pre-current, start, outcome, post-current pattern.
  Represent repeated checks within one boundary by a loop that replaces
  permission and admits loss on every iteration. Include a long-operation
  poll and a separate immediate start check. Do not unroll tool internals
  or import E into Q. The old machine owns their content proof.
* Sequence starts at 1 per channel. Count exactly through validations
  and burn. Thereafter use ordinary interior, last (65536) and exhausted,
  plus a short exact tail as described below. Distinguish expected,
  previous, older, zero, gap, over-limit and stale-channel same number.
  Keep the pending number fixed until resolution.
* Model time by order classes for prior sample, local before, owner now,
  local after, G and R deadlines. Include zero, rollback, epoch change,
  outside either bracket, equality, strictly inside and beyond each limit.
  Permit equal consecutive valid readings. A valid new G may outlive the
  previous operation's deadline within R. No reset of R or extension for
  review. Expiry and revocation can occur without a Call.

### Q state and input partitions

Logical schema below uses fixed tuples, no variable histories. Numbers
in parentheses are cardinalities. A mask of n bits has 2^n values.
Records have the product of their field sizes. Optional means add one
absent tag. All unoccupied storage is canonical empty. Init has empty
storage, free resource, retired sentinel excluded, zero counters, no
authority, no event operands, ready disposition and Issue P demand.

* Eight logical row fields are op, input, before, after, disposition, emission,
  demand and delta. Before is an exact copy of entering after (initial
  image at init), never read by dispatch. Disposition (8) is ready,
  pending, committed, positive, refused, failed, unknown or observed.
  Emission is optional Frame. Demand is (op, port, purpose). Delta has
  6 fields, touched slot, writes, deliveries, starts, exposures and
  observations. The four multiplicities are 0/1/many, observations is
  the event's actual Fact tuple below. Count even byte-identical effects.
* Image has 10 fields, winner, contenders, ledger, session, pending,
  token, work, finish, stop and counts. Winner (5) is empty or AX/AY/BX/BY.
  Contenders are four optional proposals, each (free-read bit, Frame).
  A peer is a family, with distinct per-operation child and launcher
  roles. Session has 11 fields, port (21 including idle and done plus the
  19 table ports), phase (op domain), live (10 bits for owner, lease,
  authorization, epoch, link, review, uncancelled, unrevoked, G and R),
  validation (3 bits), Open count (3), child confirmation (5 absent,
  pending, denied, lost, confirmed), sequence (9 values 1–4, interior,
  tail2, tail1, last, exhausted), clock (Time), binding (Frame optional),
  Open right bit and channel operation (none/P/V/H). The right
  is the local result of child confirmation. Audit it against the
  independent answer, including denial and loss, before Open.
* Base slots 1–22 are Issue, Bind, Burn, Terminal, Retain in P,V,H
  order within each family, Dispatch and Accepted in App,DMG order,
  Review, Reserve, Decision. Add one final evidence slot per base slot
  and one for the initial resource (45 total, slot index 46 including
  none). Ledger is 45 cells of 5 fields each, stage (7 free, pending,
  committed, confirmed, lost, abandoned, failed-before), optional Frame,
  optional Fact, write count (3), confirmation count (3). Stage describes
  the transaction. Abandonment of an existing issuance is a separate
  final record, never overwrites its original stage. Lost means committed
  unconfirmed. Preserve pending proposals separately from durable content
  (only positive write count denotes durable content). A veto before
  persistence sets stop immediately. Final evidence contains a 5-bit
  reason set for abandonment, revocation, cancellation, outcome and
  reconciliation, with the actual observations. No recursive finalization.
* Pending is optional (slot, phase, request Frame, optional response
  Frame, Fact). Phase here is proposed, sent, serviced, committed or owner-confirmed (5).
  Token is optional (purpose, Frame, port, spent bit). Purpose (9) is
  none, validation, burn, pre, poll, dispatchAck, renewedSpawn, acceptedAck
  or post. Opcode 7 delivery explicitly writes dispatchAck. Keep a spent
  witness until replacement or clearing. Work has 10 fields, flight
  (idle, armed, running, observed, posted), subaction, actual physical
  image, observed physical image, optional Fact, App and DMG submission
  slots, mount (none, open, checked, detached, unknown), move retry
  barred bit and parent sync confirmed bit. Each submission
  has 8 fields, optional intent Frame, optional execution Fact, hint ID,
  optional interpreted Frame, dispatchAck bit, renewed bit, acceptedAck
  bit and measurement (absent, equal, different, unavailable).
* Finish has 7 fields, closure Fact, wait Fact optional, inspection Fact optional,
  engine result Frame optional, cleanup error (20), release right
  (none, armed, spent), exposure (withheld, exposed, delivery unknown).
  Stop is optional (port, phase, cause, Fact, uncertainty bit, epoch-loss
  bit, containment pending/clean/failed/unknown). First three immutable.
  Counts are 10 ternary counters for App and DMG starts, move, sync,
  reopen, reservation, decision, disclosure, current-token uses and
  current-boundary completions. Only the last two of these reset, respectively
  on mint and boundary change. All cells, stop and work survive as
  evidence on loss, with live capabilities cleared.

Use the following fixed input dictionary. Values denote **operands**,
never the arbiter's verdict. Represent repeated field vectors as fixed
products. This specifies finite sizes even for simultaneous corruptions.
Use the scalar implementation below. Never form this Cartesian product in Quint.

| Domain | Alternatives and partition rule |
| --- | --- |
| op (32 including init) | init, propose, commit, confirm, childAsk, childAnswer, open, send, service, deliver, start, physical, observe, interpret, measure, advance, halfClose, eof, output, wait, reap, descendants, validateMoved, finish, cleanup, disclose, recipient, invalidate, restart, contain, inspect, fill. Slot, opcode and subaction distinguish instances. |
| Atom (17 per type) | absent, 12 concrete (proposal × peer × P/V/H) origins, retired, unrelated, fresh, swapped. Separate typed columns for every independently compared value. For two arbitrary fresh values use fresh and unrelated to distinguish equality. Submission IDs use absent, first, second, old, foreign (5), measurements absent, zip, signed DMG, final A, final B, stale, other (7). |
| Frame (15 fields) | direction (none, Open, Call, Reply, host), opcode (0–9 plus other), attempt (none,A,B,other), actual peer, claimed child, channel, nonce, grant, body (six Atoms), sequence relation (7 above), effect relation (7 from L), status (none, Complete, Refused, Failed, Unknown, invalid), primary and cleanup (20 each), payload below. Direction and opcode include comparison of raw magic and reply offset via defects below. |
| Time (8 fields) | zero, prior, before, owner, after, G, R are ranks 0–6 with zero fixed 0 and equal values tied, plus epoch same/changed. Sort distinct positive values densely. Carry order of retained samples and deadlines across edges, extend that order before discarding expired samples. Check prior ≤ before ≤ owner ≤ after < G ≤ R, positive readings, also after < R. At new issue drop old G only. |
| Fact (16 fields) | Time, cause (12 none, crash, disconnect, cancel, revoke, expire, lease loss, ambiguous, unavailable, denial, restart, clock reset), live mask (10 bits), network (256), physical (none, old, new, occupied, unknown), execution (absent, Not_Started, running, exited, failed, timeout, malformed, unknown), ID (5), held and returned measurements (7 each), primary and cleanup (20 each), evidence mask (16 bits below), defects, final reasons (5 bits), delivery (none, delivered, withheld, lost, partial), owner image (old/new). |
| Evidence bits | bound execution, clean execution cleanup, reaped, overflow, parsed, accepted status, independent owner record, clean exit, waited child equal, nonce equal, descendants gone, exact stdout, empty stderr, EOF each way, Received. Compare raw inputs independently in paired tests. |
| Defects (fixed 32-bit mask) | magic, direction, offset, version, length, trailing, argv, code, principal, launcher, generation, endpoint, roots, policy, request, operation, Release, zero fields, network, deadline, manifest, stage, stamps, set, invocation, kind, digest, length of image, destination, reviewer, decision, verification. Each bit distinguishes original from substituted field group. Use separate Frame and Fact for each side, retain all differing bits. |
| input (11 fields) | slot, port, purpose, subaction (16 none, read, write, preflight, tool, poll, spawn, attach, observe, detach, move, sync, reopen, wait, inspect, reserve), sender Atom, presented Frame, independent reference Frame, presented Fact, independent reference Fact, fill (none,0,1,2), successor (stay, advance). Before issue the reference is independent host data. Thereafter compare it to retained data too. |

Demand and phase are distinct. Phase is the next local operation in
the ordered exchange. Current direction, validation mask, port, flight,
pending stage and slot select its instance, including when a different
operation is offered. Clean host writes advance through propose, commit,
confirm. A wire write uses send as proposal, service to validate it,
commit, owner confirm, then deliver as child confirmation. Keep the same pending entry.
Renewed current between 7 and spawn and post-execution current before
remeasurement are separate from the final engine post. Interleave polls
without changing flight. Op invalidation can interrupt any phase.
Accumulate closure facts across half-close, both EOFs, output, wait,
reap and descendants. Never derive one from another.

For payload comparison use a fixed record inside each Frame
(the fifteenth field), with 20 independently typed Atom columns for
launcher, argv, principal, roots, policy, request, stage, stamps, set,
invocation, kind, destination, reviewer, decision, verification, manifest,
asset, child, grant issuer and issuance. Enclose the reference and
presented observations separately. Retain the exact compared raw values
and errors outside the finite projection in the owning layer. For time
extend only the retained prior sample and deadlines by fresh samples.
Reject incompatible extensions, representing attempted epoch change,
deadline substitution and rollback as explicit faults. Current time
validity is checked at the corresponding sampling edge.

The clock projection preserves each test because dense ranking preserves
both equality and strict order, including equality with zero. Restriction
to the surviving prior sample and deadlines preserves their relative
order, so ranking the next concrete extension commutes with this
restriction. This implication is one way. Rank traces that require
unavailable integer gaps need a concrete lift before they count. Likewise
a typed atom renaming is sound for comparisons only when injective on
distinct simultaneously referenced values of that type. Copying and
testing equality commute with such a renaming. Preserve constants, slot
membership and aliasing across edges. This gives no proof for parsing,
hashes, numeric limits, or resources exceeding the finite alphabet.

Use only applicable columns per event with unique zero encodings elsewhere.
Propose/send/childAsk/open sample identity and offered bytes. Commit/service
sample the independent source, store, physical outcome where applicable,
liveness and clock. Confirm/childAnswer/deliver sample returned bytes,
status, delivery, liveness and clock independently. Start through advance,
close through recipient and all stop events sample their actual local
facts, live scope, clock and failures afresh. Permit distinct operands
on simultaneous faults. No first-error reduction of visible data.
For group defects two raw substitutions are equivalent for Q only if
every compared equality, retained value class, disposition, error, delta
and future comparison agrees. Equality partitions must be consistent
across copies. Use the original typed columns themselves for the exact factor.
Never allocate a new atom to make an inconsistent alias pattern fit. Preserve raw fields in the owning replay gate.

For sequence projection the longest distance is two. After burn the
first current starts the repeatable region. Until terminal the only
intervening non-current Calls are 7 and 8, separated by renewed current.
A negative terminal can replace the next call. Early termination before
any current uses exact initial numbers. Launcher checks use no child
sequence. For a concrete trace choose the tail on the first repeatable
send with at most two numbers left after it, or on the preceding
repeatable send if the last Call is intervening. A zero-length fill
is allowed. Earlier sends project to interior. Induction on answered
Calls preserves the distance in the tail and every relative comparison
to the pending number. A send demanded after last maps to exhausted.
This proves forward coverage. Interior loops longer than the concrete
capacity have no converse and cannot be counted as native witnesses.

At any repeatable current, independently allow a fill input before
sending it. This represents enough successful same-boundary repeats to
leave distance d from 65536 for that send. Choose d from zero through the
longest gap to the next repeatable current or terminal, counting intervening
Calls. Derive and check this small bound from the call graph (current,
dispatch, current and current, accepted, current each need distance two).
Decrement exactly per answered Call once in the tail, never refill, never
wrap. Last permits one Call, then only close if terminal or fail on further
demand. Ordinary interior stays interior. Any concrete first exhaustion
has a last preceding repeatable current at which to select this tail.
Earlier faults remain possible on each ordinary iteration. This is an
overapproximation for unbounded interior loops, not a proof of numerical
capacity. No shortcut crosses a write, pending request or different effect.
Lift bounded witnesses from actual next numbers, expanding fills as real
current exchanges checked individually. Require concrete 65535/65536/65537
and wrap tests. Stop on an unliftable required witness.

## Ordinary transitions and durable cuts

For **each instance** in the table expose proposal with operands, pending
before compare-and-write, atomic commit, committed awaiting confirmation,
and delivery or loss. Keep the pending identity through confirmation.
An owner failure before commit leaves the old ledger. Failure after commit
keeps the new ledger without successful delivery. Permit crash, disconnect,
cancel, revoke, expire, lease loss and ambiguous response at both cuts and
after delivery before use. Also permit clean refusal before commit, an
unavailable store, and confirmed success. Never model an after-write
failure as rollback. Confirmation means owner-to-launcher for internal
writes. For a wire write keep owner confirmation separate from actual
child Reply. After commit use confirm to retain the owner result in
pending, then deliver. Mark the cell confirmed only on the last required
delivery. Record owner success with lost child delivery in the cell Fact
and the lost stage.
Do not invent extra wire opcodes. If implementation splits any atomic
group, reopen the design for its intervening cuts.

| Durable instance | Commit and consequence if confirmation is lost |
| --- | --- |
| Issue P, V, H | Register exact immutable entry with fresh ID, operator decision, operation, intended spawn and lease. No Open from an unconfirmed issue. A committed unused nonce remains excluded. |
| Bind P, V, H | Seal actual authenticated launch instance, channel, roots and argv against that issuance before Open. No rebinding or second Open after loss. |
| Burn P, V, H | Change issued to spent once under full live comparison. Lost positive Reply leaves spent and child unconsumed. |
| Dispatch App, DMG | Persist exact request, attempt, invocation, kind and held measurement once. Outstanding means possible submission even with no ID. |
| Accepted App, DMG | Persist only the matching checked receipt against that dispatch. Preserve it on loss without advancing the engine. |
| Terminal P, V, H | Retain provisional Result including failures, hints, slots, stamps and possible publication. Neither persistence nor Reply makes it a clean issuance. |
| Retain P, V, H | Seal clean Produced, Verified or Moved after exchange, closure and independent child checks. Unconfirmed retention cannot unlock the next stage or finish. |
| Review | Retain distinct authenticated decision after Verified. No Handoff from uncertain review. |
| Reserve | Atomically consume the unique request receipt slot for H nonce, child and exact Moved. Lost confirmation or later failure leaves it taken. |
| Release decision | Permanently mark the reserved right spent before private output. Lost owner acknowledgement withholds output forever. |
| Abandon, revoke, cancel, record outcome or reconciliation evidence | Close unused IDs, record veto or append known evidence to the affected slot. Fence immediately, including before the write. A failed persistence cannot reopen a session. Preserve earlier burns, hints, unresolved effects, reservations and disclosure history. |

Treat stop recording as a bounded final write per affected slot, with
before/after failure leading to fenced observation, never recursive repair.
A restart discards even confirmed live sessions, pending success, permissions
and unspent delivery capability. Preserve the exact ledger including
unconfirmed writes, close old epochs, deny reuse by either peer or attempt.
If abandonment was never committed, the old epoch itself excludes use.
No restart reconstructs permission from a record. Distinguish child link
loss from owner loss and a supervised clean half-close from either. Allow
late requests, responses, repeated restart, observation and bounded
containment after stop or release. Never use an absorbing state that
prevents testing a second request.

Audit Bind independently of Issue and Open. For each P,V,H record
entering Bind cell, proposed identity, actual writes, confirmation,
child lookup and Open count. Require first write only, exact sealed
identity preserved after loss, zero confirmation on lost Bind, no
lookup or Open right then, and no replacement by either actor. Require
one matched live child answer before Open even on a confirmed Bind.
Run clean siblings and directed before-write failure, committed Bind
with lost confirmation then same and crossed rebind, restart and
rebind, missing child lookup, refusal, lost child answer and disconnect
after answer. Check both stored binding and actual second write count,
zero new Opens and no positive traffic on each negative.

### Ordered exchange

1. Require the independently authorized inspected input for Produce,
   clean retained Produced for Verify, and clean retained Verified and live
   review for Handoff. Recheck authorization at issue, bind, Open, service,
   delivery, use, retention and finish. Compare actual peer independently
   of self-identification. After confirmed Bind, expose childAsk over
   the independently authenticated facility, then childAnswer confirming
   this launch, live launcher, generation, channel and pin. Refusal,
   unavailability, loss in transit, wrong binding or loss after delivery
   before use fences before FD 5 acceptance. No Open, Call or engine
   start. Permit Open exactly once on the confirmed bound channel.
   This lookup is separate from Bind confirmation and has no wire opcode.
2. Separate send, service and matching delivery. One pending Call from
   send through Reply, including while a write is pending. Match magic,
   direction, opcode plus 128, child, channel, nonce, sequence, effect,
   full G, result, errors and sampled time. Reject an unsolicited, double,
   mismatched or late Reply, second Call, wrong body, sequence or scope.
   A negative status, malformed Complete, broken stream or uncertain
   delivery terminates forward rights. Record the actual reply separately
   from whether the recipient accepted it.
3. Before opcode 5 require respectively no validation, 2, or 2 then 3
   then 4, each against owner evidence with its own positive Reply.
   Burn only at the corresponding Grant. Permit early negative terminal
   without successful admission. No successful terminal at this point.
4. Opcode 6 requires confirmed consumption. A matched fresh response
   can arm only its exact boundary and purpose. Grant has a post-check,
   no pre-consumption current. At other effects request pre-current,
   then a distinct forward action with actual actor, effect, object,
   network scope and live observations. Atomically test current scope
   and spend it at start. Carry an in-flight marker until observation,
   recheck and post-current before advancing. A post-check cannot pay
   for the next start. Extra in-boundary checks replace permission.
   Acks, validation, polling, cleanup and a repeated check do not count
   as the action. Explicitly offer start without permission, duplicate,
   wrong purpose, skipped and regressed effects. Invalidations clear
   authority even between positive delivery and use. Internal reads,
   source lease checks, waits and launches must refine this same rule.
5. For each submission split engine intent, opcode 7, durable dispatch,
   Reply, renewed current, spawn, execution observation, interpretation,
   opcode 8, retained acceptance, Reply, engine interpretation, current
   and measurement. Only bound clean Not_Started establishes no start.
   Allow started failure, unknown, malformed, denied, timeout and missing
   or parsed ID independently of success. Preserve diagnostics without
   upgrading them. Require distinct invocations, IDs and digests for
   archived App zip and signed DMG, neither input the final image.
   App must precede DMG. No retry even on Not_Started. Recheck acceptance
   against actual execution and held bytes. Preserve uncertainty after
   critical effects and independent cleanup failure as in engine_stop.
6. At 57 separate absent or occupied destination, authorized move start,
   exclusive rename taking effect, observation or loss, then separate
   parent sync and durable reopen at 58/59 with their own start, physical
   completion and confirmation cuts. Allow actual prior or new physical
   image under unknown observations. Never modify an occupied name.
   A possible move followed by loss requires recovery. Apply the same
   before/after distinction to candidate close and any physical evidence
   write represented by an engine boundary. Preserve unresolved mounts.
7. Opcode 9 can propose clean completion only at 39, 46 or 59 with the
   exact issuance and publication, no primary or cleanup error. Require
   Reply then orderly half-close and exact EOF both ways. Model independent
   output, stream close, wait, identity, reap, descendants and cleanup
   vetoes before retention. An early negative may report evidence only.
   Handoff child completion means moved pending launcher. Never issue a
   child Receipt.
8. Launcher uses the live owner session after normal child close. Validate
   Moved, then bracket waited (60), fresh four-file reinspection (61)
   and reserve_receipt (62) with separate launcher current checks.
   Reservation precedes final current. Require actual engine_finish
   Complete, Received, exact Receipt and successful remaining cleanup.
   Require confirmed owner release decision and one separate still-live
   private disclosure action. Consume its one-shot right at exposure,
   including possible exposure on uncertain output. Distinguish withheld,
   exposed and delivery unknown. Lost recipient confirmation after exposure
   permits no repeat. No public output of receipt, installation or remedy.

### Independent safety audit

Let b be before, x the recorded input and y the whole observed successor
including outputs. Require

    safe = InitOrEdge ∧ FrameLaw ∧ Counts ∧ Order ∧ Scope ∧ StopLaw
           ∧ Total ∧ all named implications in the control table

InitOrEdge requires the unique initial row for init, otherwise domain
membership, exact entering snapshot and assignment of every sampled
operand. Bind the snapshot directly from old variables in the sole
writer. Check the copy against the preceding row in replay. A state
predicate alone cannot establish provenance of its own snapshot.
FrameLaw equates each unlisted field to b and each touched field to
the table's operand or retained value, including exact pending and
emitted identities. Counts requires new = min(2, old + actual delta)
with only the two specified resets, at most one per one-shot instance,
no positive delivery without the corresponding service and no write
or start hidden by a stutter. Order requires the itinerary and ordered
exchange above, no progress on pending evidence alone, only the listed
predecessors for each promotion and exact next demand. Scope requires
each positive decision and actual start to match entering winner, role,
operation, origin, live bits, clocks, credentials and required network
mask, plus unused correctly typed permission for each protected start.
StopLaw preserves first stop, exclusions, possible effects, irreversible
writes and output count, allows only negative reports, final evidence,
refusals, containment and observation after stop, and forbids new exposure.
After exposure allow recipient observation but no new right.

Define Total by a separate specification table. For each offered op use
the ordered exchange and durable tables to enumerate expected predecessor
facts and compare raw operands against independent records. Compute a
set D(b,op,x) of permitted (disposition, emission, demand, delta, after)
tuples. Require D nonempty and y in D. For fully sampled outcomes require
a singleton. Use the following priority, applying actual physical and
durable facts at their *own* linearization edge before later losses.
No rule may consult a reducer guard, selected branch, mutant, observed
disposition or successor to decide which row applies.

| Entering facts and independent samples | Required result |
| --- | --- |
| Independent foreign traffic without authority | Refused, no winner changes or positive emission. |
| Already fenced or spent | Compare delayed owner requests against permanent exclusions without granting anything. Observe evidence/recipient, bounded containment or final write by its own cut rules, otherwise refuse, no forward delta. |
| Wrong predecessor, correlation, bytes, scope, time or negative status | Refuse and fence the affected live stream, preserve actual negative error pair and any prior writes. A serviced denial emits its negative Reply if deliverable. Never accept a malformed success. |
| Authorized pending write with store failure before commit | Failed with old ledger, unknown if ambiguous. Fence. An ambiguous atomic outcome with new image instead records one commit and unknown, no confirmation. |
| Committed or physically attempted, loss or uncertain observation | Unknown, fence, preserve actual old/new image and counts, record possible effect. No delivered success. Exposure counts even on partial output. |
| Other sampled veto or known local failure | Refused for denial, failed for known execution failure, unknown for unresolved critical work or cleanup uncertainty. Preserve first primary and cleanup separately, hints and containment. |
| Clean proposal, send, ask or service awaiting response | Pending with exact proposal, request or sampled response. |
| Clean atomic commit | Committed with exactly one write to its instance, no delivery. |
| Clean confirmation, valid use or next ordered action | Positive with exactly the specified delta, delivery or advancement and matching next demand. Pure inspections and recipient observations are observed. |

Compute faults from x even when b is wholly live. For example a valid
burn with unavailable old store requires zero writes, a committed burn
with lost delivery requires one retained write and zero child grants,
and the clean sibling must deliver. An invalidation after a write
cannot be reclassified as denial before it. Where outcomes coincide
in priority retain all secondary observations. Require separate
choice-coverage review of enabled inputs at every phase, including
refused alternatives. Total cannot detect an omitted transition by
looking only at reachable post-states.

For a delivered negative use the emitted negative frame and exact
status on the service row, then fail closed on the recipient row.
An independent refusal does not clear a winning pending exchange.
After stop allow late physical observation of already initiated work
without an additional start. Preserve the earlier stop frontier.
The release right is consumed by the first possible exposure even
if the recipient result has not yet arrived.

## Executable obligations for the next increment

Freeze a manifest of ordinary directed declarations and expected row counts
before running. Use unique lowercase names
`iap_<family>_<operation>_<site>_<case>_<ordinal>_run` with distinct
case-sensitive and case-folded stems. Never reuse a name for a helper,
value, action, property or file. Require one ITF per declaration and a
bijection from obligations to named assertions. Expand matrix entries to
concrete tests. Each starts at init, calls ordinary transitions, asserts
the immediate changed and unchanged observations and safe, then probes
the next request and checks its actual disposition. No fabricated state,
conditional assertion on an unreachable antecedent or test-only action.
Use deterministic prefixes with explicit operands and no zero repetitions.

* Complete all four winner combinations through disclosure. Include both
  orders of competing proposals, either submission ID order, repeated
  current, equal clock samples and valid Verify after old G expiry.
  Check three distinct burns, two dispatches, starts and acceptances,
  one move, one reservation, one release decision and one disclosure.
  Follow success with repeat release, reserve, restart and crossed issue.
* For **every table instance**, reach pending and committed independently,
  fail owner on each side, inspect exact ledger and absent confirmation,
  restart, replay the original and a crossed command. Also lose the
  acknowledgement on a surviving owner, and disconnect immediately after
  delivery. Include every negative terminal and abandonment path. At
  physical cuts check both actual images separately from observer knowledge.
  At burn check spent with zero child authority after Reply loss. At
  dispatch check possible submission with no ID and no second spawn.
  At reserve check taken even after failed final current. At decision
  check spent with zero output on loss, then separately lose delivery
  after output and require count one.
* Exercise each invalidation independently before service, after commit,
  after Reply before use, during work, after observation before post-check,
  during wait, before and after reserve and immediately before disclosure.
  Include blocked cancellation, review replacement, denied optional network,
  deadline equality for each limit, bracket failure and epoch rollback.
  Require zero **new** starts after the cut. Test known failure, unknown
  outcome, cleanup uncertainty, containment, late success and restart.
* For each opcode exercise missing prerequisite, duplicate, stale echo,
  wrong effect and negative response where applicable. Include double
  Open, concurrent send, wrong sender with exact claims, wrong attempt
  with correct sender, old channel at sequence one, old Reply during a
  new current, terminal as last legal call and exhausted before terminal.
  Vary each evidence comparison alone, including absent owner record
  with internally consistent child chain. Exercise each downstream veto
  with an otherwise clean predecessor. Require a positive sibling for
  every refusal guard. Check the exact last permitted frontier, reply,
  pending slot, errors, uncertainty, next demand and receipt absence.
* Keep command negatives separately executable in native tests. Malformed
  argv wins Usage 2 before environment, descriptors or output. Valid dry
  presence including empty denies even help with exit 1 and zero authority
  reads. Clean help needs Help_Written. Read_Authority alone never implies
  success. Cross each verb with all completions and primary, cleanup and
  output failures. Require exit 0 only for its clean matching completion.
  Check negative terminal, wrong publication, missing or duplicate stdout,
  partial output, extra bytes, EPIPE, stderr, wait and close faults. A
  child zero exit cannot override launcher failure.

### Guard-removal controls

Each name below is a distinct mutant step, from ordinary init with the
same input support and unchanged safe. Remove only the indicated comparison at
the decision that can actually change the observable. Offer the probe in
ordinary step too. The ordinary twin must refuse or fence at that exact
edge. Require the first bad event below, with every other prerequisite
satisfied. A later generic failure earns no credit.

Each row names one decision clause. The last column defines its own
safe conjunct, with the name of the mutant as suffix. Read "event ⇒ fact"
using actual delta, response or change of capability on the left and
independently decoded pre-state and event facts on the right. A count
of zero is entering count. "Keep" compares old with new. The violating
probe supplies the negation of the fact with all other relevant premises
true. Test duplicate writes at the owner compare point, including delayed
duplicate proposals, separately from a new wire send. A compare probe is
an actual offered operation, never permission to bypass an earlier check.
For rebindAfterLoss select the comparison on the **lost** Bind cell only.
Use a still-live owner, lost confirmation to the launcher and a delayed
identical compare. The child is fenced. The owner still processes duplicate
requests under its lease. At this compare the stored write count is the
owner's exclusion test. The mutation removes only that test on this
lost slot. A second write of identical bytes violates the counter audit
even if no child ever observes it. Keep a separate negative for a changed
binding and one for an already confirmed Bind.
Where a single lifecycle transition decides permanent exclusion, challenge
that transition itself and then attempt reuse.

| Step | Sole clause removed at site | Required implication |
| --- | --- | --- |
| rivalIssue | P commit winner = empty | winner write ⇒ no earlier selection |
| reuseNonce | issue nonce ≠ retired sentinel | issue write ⇒ distinct from retired |
| skipBind | childAsk Bind confirmed | owner lookup admitted ⇒ confirmed binding |
| rebindAfterLoss | Bind compare prior Bind writes = 0 | new binding ⇒ no committed binding even after loss |
| skipChildConfirm | Open right present | accepted Open ⇒ child received independent confirmation |
| ignoreChildDenial | childAnswer requires affirmative owner status | denied answer ⇒ no Open right |
| ignoreChildLoss | childAnswer requires actual delivery | lost answer ⇒ no Open right |
| trustClaim | Open actual peer = registered peer | accepted Open ⇒ authenticated endpoint matches |
| crossAttempt | Open attempt = selected | accepted Open ⇒ winner attempt |
| secondOpen | Open count = 0 | accepted Open ⇒ first on channel |
| pipelineCall | send pending = empty | sent Call ⇒ no outstanding Call |
| skipSequence | service sequence = expected | serviced positive ⇒ contiguous number |
| staleReply | delivery number = pending number | accepted Reply ⇒ exact pending number |
| wrongEcho | delivery G = retained G | accepted Reply ⇒ immutable grant echoed |
| skipProduced | consume V bit2 | V burn ⇒ delivered 2 |
| skipVerified | authorize 4 bit3 | positive 4 ⇒ delivered 3 |
| skipApproval | consume H bit4 | H burn ⇒ delivered 4 |
| selfReview | review principal ≠ producer | decision retained ⇒ independent reviewer |
| staleReview | H current decision = live decision | H positive ⇒ no replacement |
| doubleBurn | burn writes = 0 | burn write ⇒ issued unspent |
| inferBurnAck | grant use Burn confirmed | child consumed ⇒ positive 5 delivered |
| reviveAbandoned | issue excludes final abandonment | issue reuse ⇒ no abandonment tombstone |
| reviveRestart | restart invalidates token | restart ⇒ no usable prior token |
| skipCurrent | ordinary start token present | start ⇒ prior current |
| reuseCurrent | start token unspent | spend ⇒ zero uses since mint |
| crossEffect | start ID = token origin | start ⇒ same exact effect |
| ackAsStart | delivery mints start only for current purpose | start right minted ⇒ current, never 7 |
| skipPost | advance post delivered | completion ⇒ fresh post |
| ignoreAuthority | start authorization live | start ⇒ still authorized |
| ignoreNetwork | start required bits subset of G | network use ⇒ all required bits |
| ignoreRevoke | start unrevoked | start ⇒ no prior revoke |
| ignoreCancel | start uncancelled | start ⇒ cancellation barrier clear |
| ignoreExpiry | use after < G | use ⇒ strictly before G |
| ignoreOverall | issue G ≤ R | issuance ⇒ deadline inside overall limit |
| ignoreClock | delivery before ≥ prior | accepted sample ⇒ no rollback |
| ignoreLease | start lease held | start ⇒ exclusive lease |
| ignoreDisconnect | delivery link live | positive delivery ⇒ connected |
| duplicateDispatch | Dispatch writes = 0 | Dispatch write ⇒ first for kind |
| spawnBeforeAck | spawn admission dispatchAck | spawn admitted ⇒ delivered 7 |
| staleSpawn | spawn token purpose = renewedSpawn | spawn ⇒ fresh current since 7 |
| repeatSpawn | spawn count = 0 | spawn ⇒ first for kind |
| hintAccepted | interpretation status = Accepted | accepted interpretation ⇒ positive proof beyond hint |
| swapInput | acceptance returned = held | Accepted write ⇒ exact held measurement |
| reuseSubmission | DMG ID ≠ App ID | DMG acceptance ⇒ distinct IDs |
| lostAcceptance | return success acceptedAck | execute success ⇒ delivered 8 |
| moveOccupied | rename destination absent | rename ⇒ old name free |
| retryMove | move uncertainty closes retry right | unknown move ⇒ no retry right |
| skipSync | durable reopen sync confirmed | reopen ⇒ observed parent sync |
| trustTerminal | admit clean closure only on Terminal confirmation | clean closure admission and clean issuance ⇒ acknowledged terminal |
| skipEof | retain both EOFs exact | retention ⇒ both EOFs without trailing bytes |
| trustExit | waited child = bound child | accepted wait ⇒ actual child |
| skipReap | wait reaped | accepted wait ⇒ reap observed |
| skipDescendants | wait descendants gone | accepted wait ⇒ no survivor |
| skipReinspect | inspect records = pinned destination | passed inspection ⇒ fresh exact set |
| duplicateReserve | Reserve writes = 0 | reservation ⇒ slot previously free |
| undoReserve | loss preserves taken slot | reservation loss ⇒ keep committed reservation |
| foreignReserve | reserve Moved = retained | reservation ⇒ exact Moved |
| skipFinalCurrent | finish final current positive | finish success ⇒ successful post at 62 |
| skipFinish | decision result = Received | release decision ⇒ engine Received |
| skipCleanup | decision cleanup = None | decision ⇒ clean cleanup |
| releaseBeforeAck | arm Decision confirmed | armed output ⇒ confirmed decision |
| releaseUncertain | decision prefix certain | decision ⇒ no unresolved outcome |
| repeatRelease | exposure right unspent | exposure ⇒ no prior possible exposure |
| trustChild | validate owner record present | validation ⇒ independent retained record |
| ignoreNegative | delivery status = Complete | accepted Reply ⇒ positive status |
| wrapCall | send sequence ≠ exhausted | sent Call ⇒ capacity remains |
| reviveLostWrite | issue excludes lost Issue | reused ID ⇒ no unconfirmed issue |
| acceptWithoutDispatch | acceptance dispatch present | Accepted write ⇒ actual dispatch |
| repeatAccepted | Accepted writes = 0 | Accepted write ⇒ first for kind |
| skipMeasurement | advance remeasurement equal | submit completion ⇒ matched fresh bytes |
| trustNotStarted | Not_Started bound | no-start finding ⇒ bound execution |
| ignoreOutput | retain output exact | retention ⇒ clean output |
| skipMoved | validateMoved input = retained | launcher admission ⇒ same Moved |
| skipReserve | reserve callback requires confirmed Reserve | successful reserve observation ⇒ confirmed reservation |
| repeatDecision | Decision writes = 0 | decision write ⇒ first spend |

There are 71 inherited names and four additions. Keep the original
first differences, including the follow-up use after an invalidation.
For Bind loss offer both a delayed copy of the original request and
a crossed replacement as new inputs. Neither creates a second outstanding
child Call. At loss keep the bound ID permanently excluded in the lost
cell. Probe the compare on that ID, not Open. Check the actual
write count remains one even on an identical replacement. At childAsk
the lookup alone grants nothing. A confirmed Bind permits the independent
lookup. During childAnswer require denial and missing delivery separately
to withhold an Open right. Offer Open without a lookup too.

Use the original authorization on a delayed duplicate owner compare,
with the identical request and live lease. Distinguish this from permission
to enqueue new work. The sole exclusion there is the target write count.
On lost Issue and abandoned Issue the corresponding permanent ID index
entry is the exclusion on a replayed registration compare. Audit the
new registration write even though the old epoch stays closed. Never
grant a live session on these probes. For restart, retryMove and
undoReserve challenge the preservation rule at the cut itself.

For skipVerified offer 4 after only 2. Audit service immediately, then
in a separate directed mutant continuation deliver 4 and burn without
3. Test bit3 once at 4, bit4 at H burn and audit all three at burn.
Keep the direct ordinary missing-3 consume negative. For skipReserve
test **promotion of the reserve callback** from committed to successful
observation, before post-current. Offer that observation while confirmation
is pending. This is the first consumer of confirmation. Keep every
later finish and decision check, including confirmed reservation.

For ignoreOverall target the issuance constraint while now is inside
both deadlines. Once G is bounded by R, now at R also fails G. Keep
that ordinary double-failure case without claiming it isolates R.
For ackAsStart attempt to mint a start right from the opcode 7 ack
at delivery. For staleSpawn separately present the actual dispatchAck
token at spawn before renewal. For releaseUncertain probe the owner
decision while the outcome is unresolved, before any release right
exists. For repeatRelease challenge the spent output right with the
same otherwise valid delivery demand, including immediately after
a confirmed disclosure before teardown.

Avoid redundant guards that make these controls dead. For example, test
absence of an individual validation at the first positive authorization
that depends on it, allowing an attempted consume with a missing slot.
Keep invalidation as a separate event. Test a delayed already prepared
start at the cancellation barrier where the live test is decisive, before
discarding the pending work. When a veto clears all authority atomically,
mutate the veto at that transition and require the immediate erroneous
retention of a usable right as the violation, then demonstrate its use
on a directed continuation. Do not require a cleared token to remain
present for a later probe. If an independent check still prevents a
difference, stop and review the control and invariant. Never disable two
guards, change the initial state, manufacture a bad audit value or count
an unrelated violation. Require native mutation twins at the corresponding
production decision and rejection of corrupted replay observations.

## Scalar control graph and exact lengths

Number edges from 1, with init at row 0. These numbers are also
instruction addresses. Concatenation means consecutive addresses.
R is send, service, deliver (also the three launcher current cuts,
without child sequence). W is propose, commit, confirm. B is send,
service, commit, owner confirm, deliver. Use the slot or opcode as a
literal on each occurrence. The next address after a successful edge
is one larger unless a return or loop is specified.

| Instructions | Inclusive addresses |
| --- | --- |
| W Issue, W Bind, childAsk, childAnswer, Open | 1–9, 131–139, 191–199 |
| R2 for V, R2 R3 R4 for H | 140–142, 200–208 |
| B5, grant use (start), R6 post, advance | 10–19, 143–152, 209–218 |
| Ordinary R6 pre, start, observe, R6 post, advance | 20–28, 58–66, 96–104, 153–161, 219–227 |
| Submit R6 pre, intent start, B7, R6 renewal, spawn start, observe, interpret, B8, engine interpret, R6, measure, R6 post, advance | 29–57, 67–95 |
| Ordinary with physical between start and observe | 105–114, 162–171, 228–237, 238–247, 248–257 |
| B9, halfClose, eof out, eof in, output, wait, reap, descendants, cleanup, W Retain | 115–130, 172–187, 258–273 |
| W Review, validateMoved | 188–190, 274 |
| Launcher R pre, start, wait or inspect, R post, advance | 275–283, 284–292 |
| R pre, start, W Reserve, observe, R post, finish (advance 62) | 293–304 |
| cleanup, W Decision, arm (finish subaction), disclose, recipient | 305–311 |

Thus setup costs 9 each, validations 12 total, grants 10 each,
ordinary 9, physical 10, submit 3+1+5+3+1+1+1+5+1+3+1+3+1 = 29,
closure 5+8+3 = 16. P costs 9+10+27+58+10+16 = 130,
V costs 9+3+10+9+10+16 = 57, review 3, H costs
9+9+10+9+30+16 = 83. Launcher through disclosure costs
1+18+12+6 = 37. Total 310, then 311 with recipient. The full
62-ID skeleton adds (15+7+10+4+7)×9 = 387, reaching 697 and 698.
These counts exclude optional cuts only. For any expanded prefix count
each additional physical, local observation, start, invalidation, refusal,
compare, fill or restart once, each additional complete R/W/B as 3/3/5,
and a partial block by its last included ordinal. In particular the
two-contender recipe adds two (proposal and refused commit). A single
fault replacing edge j ends at j, an insertion after j ends at j+1,
a subsequent probe adds one. For any durable block starting at j,
before-store failure and new ambiguous store are j+1 for W or j+2
for B, loss at confirmation j+2 or j+3 respectively, lost B reply
j+4. Restart, original, crossed adds three. Apply W also to each
final slot after its particular stop. Count every expanded fill exchange
separately in concrete replay. Freeze exact per-trace sums including
internal callbacks and probes in the manifest. Keep both short and full
journeys, 1024 bounded Q steps and unlimited exhaustive depth.

### First differing edges

C(n) denotes exactly addresses 1 through n with one ordinary visit,
AX, first then second ID, valid equal positive samples with room for rollback, G strictly below R,
one optional network bit withheld,
matching operands, successful deliveries and no extra events. A bare
number j means C(j−1) then the indicated offer at j. Plus counts extra
edges after C(n), including the differing one. A range of names shares
a length only where listed explicitly. Use the sole clause in the
control table, at the following concrete site. A probe of an admission
stage changes only that stage's output, never fabricates downstream
work. Keep every downstream implication as well.

| Controls | Prefix and last offer |
| --- | --- |
| rivalIssue | 1+3=4, BY free read, AX commit, BY commit |
| reuseNonce, ignoreOverall | 2, retired registration or G above R at compare |
| skipBind | 3+1=4, ask before Bind |
| rebindAfterLoss | 5+2=7, lost Bind confirm then identical compare |
| skipChildConfirm | 6+1=7, Open before ask |
| ignoreChildDenial, ignoreChildLoss | 8, denied delivered or affirmative lost (Open probe 9) |
| trustClaim, crossAttempt | 9, actual Y or claimed B on winning stream |
| secondOpen | 9+1=10, repeat Open |
| pipelineCall | 10+1=11, send again |
| skipSequence | 9+2=11, send gap then service |
| staleReply, wrongEcho, ignoreClock, ignoreDisconnect, ignoreNegative | 18, wrong number, wrong G, rollback, link down or negative status on post delivery |
| skipProduced | 139+3=142, B5 through commit without 2 |
| skipVerified | 202+2=204, send and service 4 without 3 (deliver and B5 through commit at 208) |
| skipApproval | 205+3=208, B5 through commit without 4 |
| selfReview, staleReview | 189 self at commit, 216 replaced review at H post service |
| doubleBurn, inferBurnAck | 12+1=13 delayed compare, 13+1=14 grant use before delivery |
| reviveAbandoned | 3+5=8, abandon veto, W final Issue, replay registration |
| reviveRestart | 22+1=23, restart with pre token, probe use at 24 |
| skipCurrent, reuseCurrent | 19+1=20 start before pre, 23+1=24 second spend on next internal read |
| crossEffect, ignoreAuthority, ignoreNetwork, ignoreRevoke, ignoreCancel, ignoreExpiry, ignoreLease | 23, other exact ID, missing authorization, absent optional bit, revoke, cancel, after equal G below R or lost lease at start barrier |
| ackAsStart, skipPost | 37 opcode 7 delivery, 24+1=25 advance before post |
| duplicateDispatch, spawnBeforeAck, staleSpawn | 35+1=36 delayed compare, 36+1=37 request renewal admission before ack, 37+1=38 spawn with ack token |
| repeatSpawn | 41+4=45, fresh in-flight R renewal then duplicate spawn |
| hintAccepted, trustNotStarted | 43 status denied with parsed hint, 42 unbound Not_Started |
| swapInput, reuseSubmission | 46 wrong returned measurement at compare, 84 App ID at DMG compare |
| lostAcceptance | 47+1=48 engine return before ack |
| moveOccupied, retryMove | 232 occupied rename, 233 unknown observation after rename, retry probe 234 |
| skipSync | 242+1=243, request durable reopen admission with sync physically done but unobserved |
| trustTerminal | 118+1=119, halfClose for clean retention before terminal delivery |
| skipEof, ignoreOutput | 129, independent stream record at Retain compare contradicts earlier clean local report |
| trustExit, skipReap, skipDescendants, skipReinspect | 279 wrong waited child, missing reap or survivor in launcher sample, 288 substituted inspection |
| duplicateReserve, undoReserve, foreignReserve | 298+1=299 delayed compare, 299 lost confirmation, 298 foreign Moved compare |
| skipFinalCurrent | 300+1=301, finish before final post |
| skipFinish, skipCleanup, releaseUncertain | 307, independently re-read finish lacks Received, cleanup error, or fresh unresolved owner outcome at compare |
| releaseBeforeAck | 307+1=308, arm before confirm |
| repeatRelease | 310+1=311, same output before recipient |
| trustChild | 141, owner Produced absent at validation service |
| wrapCall | 15+5=20, fill zero, R post at last, send again (repeat post before advance) |
| reviveLostWrite | 2+2=4, lose confirmation then replay Issue registration |
| acceptWithoutDispatch | 32+3=35, unsolicited B8 through compare with no dispatch |
| repeatAccepted | 46+1=47, delayed compare |
| skipMeasurement | 53, substitute at remeasurement gate for completion |
| skipMoved | 274, foreign Moved |
| skipReserve | 298+1=299, successful observation offered before confirm |
| repeatDecision | 307+1=308, delayed compare |

## Executable quotient

Use a finite control graph with **relative inputs and copy instructions**.
A label such as "compare another pending contender" is relative to the
old state. A label such as "append final evidence at i" denotes a
pointwise operation on the addressed cell. Distinguish the control graph
from its exact label interpretation. The latter is part of Q, even for
a refusal. Erasing the address and returning a constant success for that
operation would give a false quotient.

### Storage

Use only scalar integers with consecutive codes in listed order, zero
for absent where applicable. Use three small products in Quint.

* Cursor (5) = pc, lane, number, carry, scope (the five codes below). pc is 1..311 above (next
  instruction), 312 closed, 313 fenced, 314 lost Issue compare window,
  315 lost Bind window, 316 unused issued ID under abandonment, 317
  abandoned ID compare window, 318 exposed with uncertain delivery.
  lane is base, extra current send/service/delivery, internal start,
  physical, observe, extra post send/service/delivery, early terminal
  send/service/commit/confirm/deliver, negative delivery, or abandonment
  propose/commit/confirm. In a lane pc is the **return address**, frozen
  throughout. Use the numbered B9 block itself for clean terminal.
  number is off, 1..4, interior, tail2, tail1, last, exhausted. carry
  is empty, pending initial pair counts below, exact,
  wrong number, other malformed, both, missing V2, missing H3, missing
  H4, unsolicited acceptance, physical old/new/occupied, or renewed.
  Use the same four correlation
  codes exact/wrong/other/both for a buffered extra Call. A pending
  omission and corrupt bytes retain both until service. Use carry
  = suspended × 5 + correlation, with suspended in the listed carry
  order (omit the four correlation entries), correlation absent or
  one of those four. This preserves physical state across a poll.
  Clear correlation on successful service. Derive outstanding stage
  from the instruction. Split the extra R lanes by purpose into
  repeat pre, repeat post, poll, renewal and internal pre, each with
  three offsets. Use the same poll offsets with a return offset of
  internal start, physical or observe when polling inside that word.
  No nested pending Call.
* Audit (5) = entering pc, lane, number, carry, scope, read directly from old
  variables. No proposed successor, verdict or "guard passed" bit.
* Edge (6) = offer, sample, disposition (8), output, effect, next.
  offer is due, foreign, unrelated/out-of-order, inspect, invalidate,
  restart, contain, late, final, early negative, repeat, poll, internal,
  stay, physical, fill0/1/2, contender, compare, or one of the distinct
  **operation sites** below. Name a site by the offered operation and
  missing predecessor or substituted field from the length table
  (one code per control row of the 75-name table, shared by ordinary
  and faulty dispatch, never a mutation enable). sample uses the
  alphabet below. output is none, offered request, retained request,
  owner reply, emitted negative, delivered positive, delivered negative,
  clean admission, no-start, start permit, ack, renewed permit, receipt,
  possible receipt, or observation. effect is keep, buffer, service,
  write, confirm, answer, spend, physical old/new/occupied, observe,
  promote, reset, fence old, fence new, loss, expose, possible expose,
  revoke right, retain right, erase slot, or final cell instruction.
  For standby after a faulty restart, retry or lost reservation use
  retain right or erase slot, with the exact retained source. Include
  consumption, validation, burn, poll, acceptedAck and post as distinct
  output codes. Include distinct twice-write, twice-start, twice-deliver and
  twice-expose codes. next is the actual requested address (1..318
  and lane, encoded as address plus 318 times lane index). Reserve
  zero offer and sample for init alone.

Use instruction-specific source selectors in output and effect. For
each copy use old addressed cell, old pending, old token, old work,
old finish, presented, reference, or empty (eight suffixes). Address
is implicit in instruction or offered slot. Encode as 8×base+source
only for a copy, with zero suffix elsewhere. For multiple columns
use the fixed parallel copy plans below, with the suffix selecting the
principal data source. Wrong address, unequal secondary column,
wrong delta, changed unlisted field and wrong demand each have a
distinct mismatch code in effect. Obtain these by comparing **actual**
writes against old storage and independent samples before erasing their
values. Never infer actual writes from equality of images. A second
identical commit still emits write even when storage compares equal.

A lane's return offset is part of lane, never encoded in a sampled
answer. Keep the entering pc until return. For a poll after a delivered
post, require a fresh post before advance. For repeat-authorization
after spend keep the original spend count until actual renewal. Only
a successful pre for a new internal action licenses another start.
Use internal lanes with the same return pc, with the actual held
subject as a parameter. A second internal action starts a new word.
For new observation of a physical outcome keep old/new/occupied in
suspended until resolved. A poll leaves that component intact.

At init use (1,base,off,empty,off) twice, ready, no output, keep
and demand 1. Live normal addresses encode the entire successful prefix, including
slot occupancy, without copying it. W after propose is pending, after
commit committed, after confirm confirmed. B after send/service is
pending, after commit and owner confirmation committed, after delivery
confirmed. Earlier completed slots have one write and confirmation,
future slots zero. Override for the initial proposal count, omissions,
unsolicited B8 and early B9 lane. At P selection keep losing identities
as rejected contenders in the exact factor. Any further compare on a
different registration challenges incumbent selection. Equal delayed
compares address the original slot. No new successful slot is possible
on the losing stream.

Use these **independent reads for safe**. Implement as literal interval
tests on Audit, separately from the forward instruction dispatch.

| Observation | Read before the edge |
| --- | --- |
| Issue, Bind, child, Open | Selection after 2. In each setup starting at h, Issue written after h+1, confirmed h+2, Bind written h+4, confirmed h+5, ask h+6, affirmative answer h+7, Open h+8. "After k" means entering pc > k within that epoch. Lost windows have one write, no confirmation or Open right. |
| Pending, grant, origin | Within R offsets 1,2 or B offsets 1..4 from send, pending exists with entering number and original port. Validation deliveries 142,202,205,208 subject to missing codes. Burns written 12,145,211, delivered 14,147,213, consumed 15,148,214. Read exact port and purpose from the enclosing block, including returned lane. |
| Work | For ordinary block starting u, permit after u+2, spent after u+3, observation u+4 (+1 with physical), post at end−1, zero completions until advance. For submit starting u, intent u+3, dispatch write u+6, ack u+8, renewal u+11, spawn u+12, observation u+13, interpretation u+14, acceptance write u+17, ack u+19, return u+20, measurement u+24, post u+27. Renewal lane completion replaces the spent token only, keeps spawn count. |
| Publication and closure | Rename 232, observation 233, sync start 241, physical 242, confirmed 243, durable start 251. For each B9 starting v, confirmation v+4, closure bits individually at v+5..12, retention write v+14. Compare again to independent stream records. |
| Finish | Moved checked 274, waited 279, inspected 288, Reserve written 298, confirmed 299, observation 300, final post 303, Received 304, cleanup 305, Decision written 307, confirmed 308, armed 309, spent 310. Both uncertain output and recipient loss retain one exposure. |
| Stop | Live before a veto only, with all applicable prior scope checks satisfied. New losses come from sample. Read pending stage and actual physical carry before clearing rights. Read the stopped-window code for permanent exclusions. In other stopped states no right exists. For a final operation read the addressed stage by the pointwise rule below. |

Read lanes by completed offsets in their own short word, with outer
prefix unchanged. At stay read the new block as untouched. Counts of
one-shot actions are the indicators above, counts of uses are zero
on mint and one on spend. Test both the observed event and the resulting
cursor. For example at 299 a promotion output violates confirmation
even if dispatch also jumps to 301, and a jump without promotion
violates Total. At 315 a write violates exclusion even with unchanged
cursor. Snapshot provenance, output constructors and counters require
source inspection and consecutive-row comparison independently of safe.

### Alphabet and inverse

The exact factor is a valuation of the logical columns above. It is
carried by the mathematical interpretation of labels and by the keyed
fixture/replay inventory, never a Quint variable, hash or lookup into
an external oracle. Use the following finite **dependent** codec. For
each row retain as residual the original applicable columns in dictionary
order, including indices, both sides and ties. A class decodes to **all**
residuals satisfying its tests in the entering valuation. For an exact
trace use its residual verbatim. For a new representative take canonical matches and
the substitutions below, breaking remaining ties in dictionary order
among bindings compatible with the whole trace. This defines an inverse without enumerating
the tuple space in step. Use direct constructors for the witnesses.

| Applicable inputs | Scalar tests and coding |
| --- | --- |
| Proposal, ask, Open, send, service, commit, confirm, deliver | Compare actual sender to winning channel independently of claims. Classify traffic by independent endpoint versus winning stream first. Compare presented and reference separately to the old slot or independent initial record. For each Frame field and ordered payload column use equal, absent when required, other. For defects take bitwise intersection with the groups read here, on each side independently. Header reads magic through trailing, admission reads argv through deadline, evidence reads manifest through verification. Include every group of each enclosed record, including zeros. Nonempty applicable difference is mismatch. Buffer discrepancies until their consumer, especially sequence versus other bytes at send. |
| Validation, start, current, issue | Live failures are intersection of required bits with complement of actual live. Owner, lease, authorization, epoch, uncancelled, unrevoked and R apply throughout, G once issued, link on the corresponding active endpoint, review from review use through release. Compare network bytes for equality at binding, require bit 7 clear, P low five all set, V/H low five clear, and test demanded bits AND complement of G nonzero at use. Retain all eight bits per operand. Time tests are the individual adjacent inequalities above, positivity, epoch, R bound and immutable deadline comparisons, using the retained order. |
| Physical, observe, interpret, measure, accept | Classify actual image as old/new/occupied independently of known/unknown observation. Compare held, returned, kind, invocation and both IDs to their own slots. Read execution enum, bound, clean execution cleanup, reaped, overflow (negative polarity), parsed, accepted and owner record independently. A hint is copied whenever parsed even with failed status. Bound clean Not_Started has a separate no-start output. |
| Terminal, closure, wait, inspection, finish, decision, disclosure | Test clean exit, matching child and nonce, descendants gone, reap, stdout, stderr, both EOFs, owner record and Received separately where consumed. Compare stamps, set, decision, Moved and Receipt with retained originals. Read primary and cleanup independently as zero/nonzero. Distinguish none, delivered, withheld, lost and partial, including possible exposure. |
| All cuts including stopped traffic | Read cause, final reasons, actual old/new store, actual delivery and errors separately. Copy all observations, even on a refusal. Authorization to initiate and outcome after initiation are different tests. |

At a clean issue compare split ordinary into the four scope codes
below. The first two underlying tests are equality of actual G and R
deadlines and equality of the optional grant mask to 0x60. Store
these outcomes separately from network use. At all other letters
use sample codes ordinary, wrong sequence, other bytes, both, denial,
known failure, ambiguous old, ambiguous new, lost, partial, unavailable,
physical old, physical new, occupied, unknown old, unknown new, no-start,
hint failure, cleanup uncertain, withheld, or isolated discrepancy at
one of the 75 sites above. Only use a site code at its instruction or
the corresponding operation in another block. In particular clean input
to a premature operation has ordinary sample, with the missing fact
read from Audit. Never encode a missing predecessor as a sampled bit.
For isolated discrepancies use the individual primitive column (e.g.
cleared lease, expired G, replaced decision, absent record), not the
computed permission. Name the same code for the same primitive at
repeated sites. Where an earlier letter buffers bytes, classify only
the fields it reads. The later comparison of a sampled independent record with those
bytes is an input at that later letter. For instance a retired nonce
offered for comparison at 2 is the nonce in the proposal. To keep
this correlation, use the following initial-proposal refinement.
Classify a proposal on receipt as fresh or retired, rejecting other
structurally bad registrations at admission. Replace the pending count
at pc 2 by (fresh, retired) with sum 1..4 (14 codes), choose the
compared class by nonempty count and read the selected nonce from
storage. The reuseNonce trace offers retired at 1. The preferred
ordinary proposal is fresh. The P clock and grant are sampled at
actual registration. At V and H use one pending fresh or retired code
until commit. Distinguish a collision with a prior operation in the
general mismatch class. Use sample suffix fresh/retired on registration
proposal and selection, present only when the corresponding count
is nonzero for selection. For B7 and B8 the returned owner comparison is sampled
at commit against the fixed request. Distinctness of the **submitted**
ID must already be tracked at observation. Use two additional
suspended codes for equal App ID or different at DMG execution
observation. Use the corresponding sample suffix at 80 and copy
through interpretation, send and service. For reuseSubmission observe
the same parsed ID at 80, interpret at 81, send that ID at 82,
service at 83, compare at 84. This tests cross-kind uniqueness only
at the owner compare. A different ID substituted between those edges
is an independent correlation fault. A substituted held measurement at 46
is on the independently returned side. In every case compare the
request to any new reference too. A mismatch in a second field
cannot be repaired by deleting just the ID test.

For every other buffered request compare fixed fields at first read.
Pending correlation stores the mismatch until service, including when
a later independent record happens to repeat the substitution. At
service combine the two correlation pairs by componentwise OR. A
successful service fixes every subsequently reused operand by equality
to the original or by binding its first independent value. If service
leaves a further comparison to commit, the independent half is sampled
at commit. Never reselect the bound half. A repeated service or
delivery outside its stage is a wrong predecessor.

For multiple discrepancies at a single test conjunction
use other bytes for structural mismatch, denial for a scope veto. A
second failed conjunct still vetoes under any single deletion. Keep
sequence and other separate through service. Apply the priority below
to different groups. Carry actual effect on a fault with a suffix
none, old, new, occupied, delivered, partial, exposed, possible exposure
as applicable. Primary, cleanup, hint and reason **copies** execute
independently of that priority. E.g. mask 0x80 with good low bits
fails issue, a missing required low bit also fails, a valid grant
missing one optional requested bit isolates network at start. Invert
a bit fault by changing that bit on the specified side, a mismatch
by a different typed value, a relation by the stated order, a delivery
by its actual outcome. Never invert a multi-fault residual by dropping
all but the priority winner.

### Total on scalars

Use the following independent function of Audit, offer and sample.
Compare **all** Edge fields and Cursor to its result. The following
defaults apply in every row. Keep untouched values, output none,
effect keep, next equal to resulting address and lane. Each effect
copies the actual observation into delta. Each pending request copies
presented, service copies reference to response, commit copies pending
to its addressed slot with the independent store observation, confirm
copies owner evidence, delivery copies actual reply, spend targets old
token, physical and observe copy actual Fact, finish copies actual result.
Emission reads the specified request or response, never the successor's
newly granted authority. Simultaneous diagnostics write first nonzero
primary and cleanup independently, retain parsed ID, accumulate reason
bits and preserve prior uncertainty. Compute count increments from
write, successful confirmation/delivery, actual start and possible
exposure at their own edges. Owner confirm on B updates pending only.
Use the prefix indicators above for old counts. Reset uses on mint and
completions on origin change only.

1. Dispatch independent foreign traffic to refused/keep, even while
   pending. Initial propose increments the free-read count (pc stays
   2 after the first), pending/buffer. A repeat by the same contender
   refuses. Select any present proposal at 2. Reorder its name to
   first, keep the others for delayed comparison. A bad independent
   contender cannot fence a different winner. Distinguish an actual
   competing compare from foreign traffic. Refuse delayed owner
   compares with prior selection or prior write, even if byte equal.
2. Inspect returns observed/observation. At 312..318 refuse forward
   actions, including every delayed replay. At 314/315/317 apply the
   lost Issue, lost Bind or abandonment exclusion at identical compare
   before generic refusal. Record a second write if this comparison
   is faulty. Restart closes these live compare windows to 313,
   preserving permanent exclusions. A clean recipient at 311 observes
   and goes to 312, loss gives unknown and 318. No new exposure.
   A second disclose at 311 tests the spent bit first. After stop
   late outcomes, containment and final records use the pointwise
   instructions below. No effect can reenter 1..311.
3. For a due offer read the letter at pc or in lane. Accept an extra
   R at any repeatable current site or within the same consumed boundary
   without pending exchange. First edge is send. Return after delivery
   to the interrupted instruction, replacing the appropriate permission.
   The frozen outer suspended value for a poll inside work is restored
   on reply. Use separate internal physical codes old/new/occupied
   crossed with the outer suspended value only while awaiting internal
   observation. No recursive internal word.
   Poll never creates start permission. Distinguish a fresh pre or
   renewal before use from a poll. If a poll replaces an unspent pre
   or renewal, rewind to the corresponding R request before start.
   A renewed spawn check after spawn leaves count one. For an internal
   action take R pre, internal start, optional physical, observe, R post,
   return with no transferable permission. Enter directly on its first
   send. Use the current block's pre-request address for resumption
   when a new pre is required. Stay at a plus end sets pc to its
   first instruction. Early negative B9 from an open idle channel
   enters on send and ends fenced, never retained as success.
   Fill d at a repeatable interior send sets tail d without sending,
   positive/reset. For the first repeatable current allow fill from
   exact numbers too by expanding the intervening successful repeats.
   The first repeatable site in the wrapCall trace is address 16.
   From sequence 2 insert 65534 successful current exchanges to
   reach 65536. Equal live times suffice. Send one more current after
   its Reply without advancing to challenge exhaustion.
   No second fill in tail. Open sets 1. Matched answered child Calls
   increment 1..4 to 2..4,interior or decrement tail to last then
   exhausted, interior remains interior. Reset off after channel close.
4. For premature offers use the **same** instruction as the addressed
   operation. Permit buffering B5 at 140 or 206, R4 at 203
   and B8 at 33, jumping on send to 144, 210, 207 or 45 respectively,
   with the corresponding missing code. Service checks correlation,
   4 checks 3 there, 5 and 8 check evidence at compare. Preserve
   omission through compare. No acceptance from a self-consistent
   unbacked B8. Other named early operations test the table's missing
   prerequisite at admission, with all independent values still
   checked. For example 37 before delivery can request permission to
   enter renewal, 38 can offer spawn, 243 can request entry to durable
   reopen, 119 can request clean closure. Check admission separately
   from actual start or issuance. Add the corresponding implications
   to safe (renewal admission implies ack, durable admission implies
   sync observation, closure admission implies delivered 9). At 53
   measure checks bytes for completion, at 42 no-start classification
   checks binding. Audit these immediate outputs too. Other wrong
   predecessors or wrong stream operands refuse and fence on the
   affected stream. Service denial records the actual negative reply
   and enters negative delivery with rights cleared if transmissible,
   otherwise stops immediately. Delivery there records delivered
   negative or loss and ends stopped. No positive outstanding response.
5. Decode faults before applying clean updates. Pre-initiation mismatch
   or denial refuses, known failure or unavailable store fails, ambiguous
   old is unknown. Zero forward delta. Once initiated, record sampled
   physical old/new/occupied, committed new, actual delivery or possible
   exposure **first**. Ambiguous new writes once, unknown. Lost confirm
   or Reply keeps any commit as lost, unknown. Partial or uncertain
   disclosure spends and goes to 318, withheld fails without exposure.
   Unknown observation, unbound no-start, unresolved critical dispatch
   or cleanup uncertainty gives unknown, other known failure failed.
   A delivered malformed or negative Reply has zero accepted grants.
   Invalidate/restart and vetoes fence with old stage retained, pending
   committed becomes lost. Set pc 314 or 315 on lost Issue or Bind with
   owner still processing, 316 on abandonment of unused issuance, 318
   after possible exposure, otherwise 313. Restart always revokes
   capabilities. Clear lane, number and carry on stop except negative
   delivery. Loss of Reserve retains written count one, unknown move
   bars retry. The clear, preservation and retry decisions have explicit
   effect codes, including their erroneous opposites.
6. Otherwise advance one letter. R/B send and W proposal give
   pending/request/buffer. Service gives pending/owner reply/service.
   Commit gives committed/none/write. Internal B confirm gives
   pending/none/confirm, W confirm positive/none/confirm. Delivery is
   positive/delivered positive/answer with purpose given by the block
   (7 ack, 8 acceptedAck, 6 pre/poll/renewal/post). Distinguish
   the actual minted purpose in the output code, including erroneous
   start permit on 7. Ask is pending/request/buffer, affirmative
   answer positive/clean admission/answer. Open, use, intent, spawn,
   other start and disclosure give positive/spend with respectively
   admission, consumption, start or receipt output. Physical records
   actual image, observation records independent knowledge. Old or
   occupied cannot promote a required new image. Interpret, measure,
   validation, closure and finish steps are positive/promote on
   matching evidence, advance positive/reset. Terminal and retain
   use the W/B rules. Complete lanes return as above. On every
   successful transition retain only carry needed at the next letter,
   clearing it at resolution.

**Pointwise instructions.** For stopped evidence use a symbolic output
whose denotation is a fixed finite table, evaluated independently for
each addressed column. This avoids a product of 23 final stages.
For each final i project only (stage in the seven stages above, writes,
confirmations in 0/1/many). Compare address equal/different. Different
is identity. Equal permits proposal from free, commit from pending,
confirm from committed only. Successful edges set pending/committed/
confirmed respectively with W dispositions and increments 0/0, 1/0,
0/1. Before-store failure gives failed-before with 0/0, ambiguous new
gives lost with 1/0, lost confirmation gives lost with 0/0, interruption
abandons pending or loses committed. Other pairs refuse unchanged.
Restart applies interruption simultaneously. Apply the same table
on 316 for the distinguished abandonment W, entering 317 on confirmation
and 313 on its failure. Final records cannot recursively create slots.
For late observation select already initiated unresolved work only,
copy actual evidence and retain uncertainty, else refuse. Containment
maps pending to the sampled clean/failed/unknown, preserves a resolved
result on repeat. Neither changes first stop or forward rights.

Encode these conditional outputs as scalar instruction codes in Edge
(one per propose/commit/confirm/interrupt/late/contain times applicable
sample, using a reserved range following the base codes, including
a conditional disposition code). They denote **all arms**, including
refusal. Require extensional equality in Total by the seven literal
stage cases, both address cases, both outstanding cases or four
containment cases as applicable. Compare increments and copy selectors,
so equality holds for every initial counter and value. No nondeterministic
guess of a prior cell, successful arm or unresolved effect. Apply the
selected arm in the exact row inventory. Check pointwise that one
increment requires free history through pending and no later arm
increments again. This is why independent stopped writes, even in
arbitrary interleavings, need no vector of visited addresses. Do not
treat a conditional label as evidence of a particular successful write.

**Selector discipline.** Read these as Mealy outputs on the observed
cut. For a ready compare the complete predicate is live scope AND
identity AND predecessor facts AND uniqueness. For a duplicate retain
the original ready comparison and test only still-applicable live
conditions, identical operands and uniqueness. A lost-window compare
is an owner operation on the still held lease, not a child operation.
For acceptance, lookup dispatch by invocation. Absence is one failure,
present but unequal is a different failure. Compare all independently
supplied execution facts even on absence. Neither missing dispatch nor
missing confirmation may be retested as a phase mismatch. For B8 at
33 the challenge is to the owner with a matching independently supplied
execution report. It never sets the local spawn count. For the delayed
lost or abandoned Issue index compare challenge the same ID, with no
second winner selection. The action under test is a registration write.
At 307 sample outstanding uncertainty before initiating the decision,
distinct from an ambiguous decision store. At 299 the comparison is
against the actual Reserve slot, never the offered callback status.

For each normal positive guard g in the table substitute true only for
g at the indicated operation. For ackAsStart g is the purpose test on
mint in addition to normal ack delivery. For trustNotStarted g guards
the no-start classification. For reviveRestart, retryMove and undoReserve
g guards the mandatory update at that cut. Skip just the update,
recording the retained token, remaining retry eligibility or loss of
the taken bit respectively. Exercise attempted use of the resulting
local capability separately from any later independent owner veto.
For ignoreChildDenial and ignoreChildLoss the erroneous right is the
answer's actual output. For skipVerified audit the positive service
reply itself. For each late veto inspect the immediate actual write,
admission or mint, even where a later check would still withhold
disclosure. Keep ordinary directed probes for the later guard too.

### Correspondence argument

The quotient is of **labelled prefixes**, with exact values as parameters
of copy instructions. It is not a claim that bare pc determines the
bytes, or that every final slot is simultaneously free. Relate a
logical prefix to a scalar prefix when the cursor has the indicated
prefix interpretation, Audit is the entering projection, and applying
its output instructions to the retained parameters gives the entire
logical row. Use this relation also on every failure edge. The following
argument is for the dictionary classes, before integer-clock, sequence
capacity and E/native lifting.

* Empty storage satisfies precisely the init equations. Conversely
  decoding init writes nothing and leaves the unique empty image.
  No arbitrary old masks, acknowledged writes or new initial starts.
* Induct on length. For a live prefix all successful prior comparisons
  are equalities or fixed order tests. Thus each retained successful
  credential can be referred to by origin, the current token by its
  mint and the answered number by number. The only extra initial
  information used on selection is membership among the pending
  proposals. Permuting the four pairs **as indices** preserves the
  action of selecting one, with same-peer and same-attempt tests
  evaluated on the original coordinates. No permutation of a peer
  alone is assumed to exchange a diagonal pair with a neighbour.
  An unmatched Call keeps its number and correlation until service.
  Missing prerequisites cannot advance past their first consuming
  comparison. Physical image remains separate until observation.
  Thus advancing one successful letter makes exactly the indicated
  increment, and returning from a loop preserves the enclosing
  history except for its explicitly replaced rights and samples.
* Classify any logical input by the tables. Bit intersection is zero
  exactly when every applicable bit has its required polarity. Equality
  to the retained original on both sides implies mutual equality, while
  two equal substitutions still fail comparison to the original.
  A conjunction fails after deletion of one clause precisely when
  some other failure remains. This proves the isolated/multiple split
  for ordinary and single-deletion steps. For different priorities
  the earlier veto controls promotion, while the independent effect
  suffix and parallel copies preserve every later observation. In
  particular two failures with distinct cleanup, actual publication,
  hint, owner success or exposure give distinct interpreted outputs.
  A foreign refusal changes no pending state. Denial, old failure,
  new ambiguity, lost acknowledgement and loss after use preserve
  respectively no authorization, old storage, new storage, committed
  history and actual use. These exhaust the stopped-entry cases.
  The pointwise identity for every untouched cell and the seven-stage
  table for the addressed cell commute with restriction to each index,
  hence with their finite product, including interrupted writes.
  This gives a forward edge with the same disposition and exact delta.
* Conversely take a related entering prefix and an enabled relative
  operation. Choose the matching origin by copying, an unequal value
  by substitution, a pending contender by rank among present entries,
  an unused one among absent entries, and a repeated compare by the
  saved identity. Choose nonnegative ranks by inserting ties and strict
  blocks into the retained order. Use only applicable primitive
  substitutions. In particular choose rollback only with positive
  prior, older only when it exists, an absent optional network bit
  only for a grant omitting it. For tests depending on retained data
  use the total relative selectors below. Physical and delivery choices
  are made only at their own cuts. A pointwise instruction always
  lifts by applying it at the supplied address, including the refused
  arm. Each construction gives exactly the indicated next cursor
  and copies by the same case split. Induction therefore lifts paths
  without guessing a later ledger or changing an earlier sample.
* For exact input x, encoding keeps x as residual, so decoding the
  pair returns x component by component. Conversely re-encoding any
  compatible residual reproduces its tests and instruction. Applying
  this identity successively recovers even a specific simultaneous
  corruption trace. Check generators and decoders in both directions
  on the manifest, including the ordinary twin of each mutant. Reject
  inconsistent residuals, never repair them by changing the prefix.
* Safety reflection follows by a first differing row. A wrong
  predecessor, phase, right, count, confirmation, start, publication,
  output or stop differs in Audit versus Cursor and Edge under Total
  or a named implication. An erroneous byte copy or frame change
  differs in the source plan or mismatch code. A wrong conditional
  arm differs pointwise. Conversely a failed scalar comparison on an
  instantiated arm gives the corresponding logical disagreement.
  Check universal copy laws by substitution of the indicated old
  column, including canonical empty. They require no equality between
  different parameters. This proof relies on the sole writer, actual
  delta observation and exact codec laws. Veil checks the scalar
  machine, not the native implementation of those laws.

**Domain of relative choices.** Do not generate empty classes. Use
operation-local alphabets. Reserve the isolated rollback site for
positive prior with room below it (zero fails positivity too), expiry
at G alone for G strictly below R, and missing optional network for
a non-full grant. To avoid an existential choice of old data, carry
the following additional small live discriminator in Cursor and Audit
as one scalar. It is the product of G equal R versus below, and
optional bits all present versus some missing (four values, plus
off before sampling or after stop). Set at issue compare, keep to
next issue, sample again there against unchanged R. Preserve P
network for later matching comparisons in the exact factor. At entry
to each new issue use off for the previous operation, keeping prior
order in the exact factor. For dense order classes there is always
a positive rank below
a positive prior by insertion. Issue with no prior cannot roll back.
At a full grant a prohibited bit still challenges general network
denial. Use literal matched or mismatched relative classes for general
faults, never enumerate impossible precise subrelations as separate
choices. An impossible isolated fault is absent there, its simultaneous
faults remain in the general classes. Previous, older and exact fault
indices are residuals of mismatch. Positive permission always has
a matching operand. For incompatible later offered bytes compare to
the retained original and take mismatch, never assume a new reference.
For each cursor use a finite case list of the applicable rows above,
with out-of-order refusal always represented. Require both source
coverage of the list and nonempty inverse constructors, including
fault continuations, independently of the state predicate.

## Size, compiler and verdict discipline

The implementation budget is five old scalars, five new scalars and
six edge scalars. Use offsets and block tests, not 311 expanded actions.
Most inputs share the same due letter or generic refusal. Use one
ordinary finite index for the applicable list, grouping equal copy
programs. Never enumerate residuals or cross every probe with every
address. Compile the pointwise tests as first-order cases. Count actual
reachable rows including Audit, faults, loops and after-stop operations.
Neither this width nor the earlier diagnostic counts establish resource
feasibility. Require the actual standard run within the search policy.

### Guided refutations with ordinary support

Use a single writer F(old, offer, sample, deletion). For clarity the
nullary declarations have the following shape, with choose inside
the common action and a single simultaneous assignment at its end.

    action step: bool = relation("clean", "none")
    action skipReserve: bool = relation("reserveObservation", "skipReserve")

The first argument selects only a preferred list entry. The second
is read only at the corresponding semantic clause. In this example
the preferred offer at 299 is observe, and the only changed term
is confirmed(Reserve) in admission of that observation. With ordinary
dispatch the entering stage is committed and the observation is
refused. With deletion the output promotes an unconfirmed reservation.
The Audit test pc > 299 fails on that edge. No release or second
mutation is needed. Use the same construction for each table name.

Ordinary step selects
deletion none. Each nullary T selects exactly its named clause deletion
in F. Use the same ordinary finite list in all actions. Give each
action a total preferred **input index**. For step prefer the clean
letter through recipient. For T prefer the same letter except for
the explicit offers in its prefix table, selected by entering address,
lane, carry and number. For example on rivalIssue at 2 prefer another
proposal at count one, commit at two, then the delayed compare at 3.
At 1 for reuseNonce prefer retired, at 80 for reuseSubmission prefer
the App ID, at 10 for skipSequence prefer the gap. Preserve the
specified held values through each intervening due offer.
For repeatSpawn at 42 prefer renewal until renewed then the second
spawn. For wrapCall distinguish last and exhausted. Elsewhere use
the ordinary preference. No guide variable, assumed prefix, new init,
assignment shortcut or guard on safe. Split the input selection from
the deletion constant. Implement the preferred index by literals,
independent of whether F will accept it.

Use a draw from 0..63. On zero draw uniformly from the entire applicable
list, otherwise take the preferred entry. Keep one shared dispatch
after selection. This changes frequencies only. For each old cursor
and each applicable index the zero route exists in step and every T.
Conversely every preferred index occurs on that route. Require a
source membership assertion for each preference and a directed
ordinary transition for every guided input. Compare the exact old
state, operands and every output against F with deletion none up to
the first difference. At that edge require the ordinary refusal,
fence or correctly withheld right and the named erroneous action,
with the changed clause the sole reason. For a successful ordinary
delivery with wrong mutant mint, compare the mint itself. Keep
directed continuations separate from the first invariant failure.
Do not claim sampler identity or credit a different counterexample.

For independent uniform draws the event of never taking the zero
route for n edges has probability (63/64)^n. Every listed first
difference and ordinary disclosure has n ≤ 311, so success probability
per sample exceeds 0.007 and the probability of missing any one
specified target in 20,000 independent samples is below exp(−140).
The union bound for 75 targets is 75 exp(−140), without independence
between controls. The 1,000 ordinary samples miss the short disclosure
with probability below exp(−7) under the same assumptions. Full joins
are directed obligations. These are sampling bounds, not statements
about seed 42, evaluator scheduling, elapsed time or actual traces.
Require inspection of draw lowering and actual Rust results at the
fixed seeds and bounds. No seed shopping, reroll or repeated timeout.

Follow [source encoding](veil-source-encoding.md),
[compilation limits](veil-compilation-limits.md) and
[pre-state binding](desktop-image-prestate.md). Use small named records,
closed scalar domains, total first-order helpers and finite nonempty
explicit oneOf choices. Avoid wide derived products, long spread chains,
recursive generators, partial indexing, maps of histories, implicit
defaults, higher-order action dispatch and random draws inside pure
helpers. Use Rust-supported concrete then/expect prefixes and positive
bounded reps as in desktopimage. Keep choice and parameter names fresh
across expanded actions, no shadowing of mutable variables, fields in
scope, imports, builtins or generated raven_ names. Use distinct names
for actual arguments, old projections, proposed values and next demand.
No reads of uninitialized variables. Bind every RHS before a single
simultaneous assignment with one bare local per variable. No interdependent
writes through definitions. Inspect lowering for old versus new aliases
using mirrored distinct peers, previous versus next sequence, pre-burn
versus spent and reservation versus release. Compare raw successors with
Rust and hand-derived rows. Reject unsupported Rust forms, ambiguous
binding, lost guards, disabled refusals or changed choice order.

Require standard compiled Veil with separate unique resolved raven_inv1
and raven_defined selectors, correct init, ordered step expansion,
mutable fields, property bodies and definedness including unsuccessful
choices. No extra assumptions, constraints, depth cutoff or backend
override. Stop on missing ordering instances, proxy, simp, grind,
abstraction or doesNotThrow failures, even with a displayed count.
No private checker, converted traces, hand-selected smaller model,
pin change or shared installation repair. If estimates prove excessive,
return for review with the specific failed stage. Preserve obligations
and prove any later encoding equivalence before changing the source.

## Coordinator acceptance and subsequent replay

Only the coordinator executes these future obligations. First review the
model, the concrete input partitions, cut inventory, witness lengths and
control-to-guard mapping. Check `raven veil install --check` readiness.
Use `python3 -B scripts/migration/formal.py` with each following argument
sequence separately. M denotes the proposed file, D and S distinct private
directories under .raven, T exactly one named mutant step above. Each line is a separate
argument vector directly after `formal.py`. Use actual file and directory
names. Both selection paths use only nullary actions. Never pass a
relation application, multiple steps or a sampler argument.

1. `raven quint check M`
2. `quint test M --backend rust --match '_run$' --seed 12345 --out-itf 'D/{test}.itf.json'`
3. `quint run M --backend rust --invariant safe --seed 12345 --max-samples 1000 --max-steps 1024 --n-traces 1000 --out-itf 'S/{seq}.itf.json'`
4. `raven quint verify M --invariant safe` on ordinary step. Require exit
   zero, error-free ok, no violation, positive explored count, exhaustive
   default termination and exactly holds safe with Veil.
5. `raven quint refute M safe --step T --seed 42 --sim-samples 20000 --sim-steps 1024`
   separately for every T. The positional property is safe. T selects
   the faulty relation, never the predicate. Require Rust first, exit
   zero and exactly violated safe with the intended reachable counterexample.
   Inspect the complete prefix, first differing input and failed conjunct.
   Verify the same prefix against ordinary guards. Exit 1 is the opposite
   verdict, 2 usage, 3 no verdict. Neither a failed test, a violation of
   ordinary safe, undefinedness, nor any nonzero exit kills a mutant.
   Missing witness or inability to distinguish the selected step leaves
   that obligation open. Do not use the default 60-step refutation depth.

Require actual directed assertions, nonempty exact inventories, both
successful journeys and all negatives. Retain source and import hashes,
options, bounds, seeds, tool versions, Raven commit, engine, state counts,
trace paths and digests, final statuses and complete stdout and stderr log
paths. Reuse intact identical passes only. Consult normal search history.
Two heavy jobs globally, long jobs last, 180 seconds per search unless a
longer limit was justified and recorded first. No identical timeout retry.
One isolated retry for a system kill. Only after native no verdict may
one named model use Java with recorded reason and immediate teardown.
Missing readiness, compiler or evidence, timeout, partial log, conflicting
verdict, unexpected witness or teardown failure keeps the gate open.
No dependent stateful Odin work until independent review and the formal
gate succeed. No new exact algorithm. Require a reviewed Lean theorem
and proof first if one becomes necessary.

### Separate current-consumer gates

Use one strict inventory with separate projections under tests/desktop_image.
The original [engine replay](../../tests/desktop_image/replay/README.md)
keeps its own inputs and executable. No Odin driver is the external
ledger or the Python supervisor.

| Rows and observations | Direct consumer and comparison | Remaining obligation |
| --- | --- | --- |
| Q childAsk/answer, Open, send/service/deliver, confirmations, invalidations, restart, late probes, half-close and EOF | Production approval_channel_darwin.odin with approval_wire_darwin.odin and approval_records_darwin.odin in each actual local role. Drive transport and owner responses as independent inputs. Compare bytes, pending identity, sequence, response, rights, deadlines, closure and denial. | Independent host authentication, cancellation order and remote writes require host evidence. |
| Q current, poll, intent, dispatch, renewed permission, execution, interpretation, acceptance, measurement, terminal | Call the actual session transitions used by Engine_Effects.validate_produced, validate_verified, validate_approval, consume, current and execute. Compare local requests, ack purposes, invocation, hints, retained tuples, uncertainty and Result. | Match observed calls to the engine journeys below. A session probe need not be a possible engine call. |
| Q validateMoved, launcher currents, waited, reinspect, reserve, finish, cleanup, decision, disclosure and recipient | Production launcher_finish_darwin.odin and private bridge. Compare Engine_Launcher calls, independent wait, four-file records, exact Receipt, output counts and failure suppression. | Actual decision persistence and delivery beyond local output remain external. |
| E init and every ordinary E row | Existing public machine replay compares op, input, s, reply and requested including all nested fields. | This driver does not run the native tool engine or authenticate a channel. |
| Exact E/Q joins 1–39, 40–46, 47, 48–59, 60–62 | Separate fixture journeys through engine_produce, engine_verify, external review then engine_handoff, and engine_finish. Observe actual callbacks and results including repeated engine_current, engine_complete, engine_stop, interpret_tool_result and engine_reinspect_records through their public callers. | Check every exact ID, subaction and physical cut, including candidate close, occupied move, sync and reopen. Require full native negative journeys for reachable cuts and report any unobservable internal decision. |
| Command entry and output, spawn, lease, roots, descriptors, drains, cancellation, wait/reap, descendants, EOF and final private IO | Paired foreground release_launcher.py and tests/desktop_image/approval.py host cases plus command.odin, command_authority.odin and private command host. Exercise parse_image_command, decide_image_command, validate_image_command_authority and image_command_exit_status on real observed results. | Compare both ends' identities, argv, handles, bytes, timing order, output and errors. Keep public IO negatives separate. |
| Q proposal, compare, commit, loss, abandonment, reconciliation, restart, all durable cells and exclusion history | Recording owner in isolated host tests observes requests, returns controlled independent facts and records both sides of each cut. Compare local reaction and trace of attempted writes. | No deployed owner here. Durable deltas, uniqueness across processes, competing commits, nonrollback, independent confirmation and release serialization stay open until separately exercised against the provisioned owner. |

### Replay link argument

Give each retained trace an independent row inventory. Require the
unchanged scalar ITF plus the residual binding for every row. Supply
directed bindings from literal fixture inputs fixed before execution.
For a simulated class use its inverse constructors against the retained
fixture prefix. Check re-encoding against every original scalar,
including actual source selectors and the selected pointwise arm.
A membership assertion alone cannot substitute for exact comparison.
Keep raw inputs beside their trace, never rewrite a trace to add fields.
For each change of an applicable bit, either side, absent column,
alias or combined error require codec round trips and compare decoded
copies with the independently observed row. Key each projection
by trace, row, layer and within-row ordinal. Add journey, exact ID,
occurrence, actor, channel, sequence, opcode and cut where applicable.
Require a total field-to-layer manifest for op, input, both images, demand,
disposition, emission and delta, including each cell and nested Fact.
Split shared fields across every observing layer and compare equality.
Keep raw R, Policy, G, prior, echoes, all Result fields including Tool_Error,
phase, publication, completion and both diagnostic slots, stamps, actual
measurements, execution scope, clock samples, network bits, invocation
history up to the existing 96 bound, live and held identities, physical
images, cleanup, output bytes and wait results in the relevant codec,
native or paired host gate. Use synthetic private fixture data only.
Record exact E progress, content, tickets, mount, publication, custody,
reconciliation, cleanup and original roots even when Q sees no change.
Never use an expected output as the next layer's actual input. In paired
runs pass the observed value across the boundary. In isolated runs inject
only independently specified environmental inputs and mark the remote
half outstanding. Check before against previous actual after, counters
against recorded effects and all unchanged fields against actual storage.

A joined fixture starts from empty consumers. For each next Q row
consume exactly the ordered callbacks assigned to it. For repeated ports
use the full E multiplicities above, with each additional repetition
itself an ordinary Q path from init in the joined trace. Do not substitute
one representative's output for another's. Require directed joined traces
for both attempts, all winners, both ID orders, all exact boundaries and
each cut family. Retain the short Q traces too. For fills compare every
expanded exchange and exact number. A short Q path or late adversarial
input outside the engine language still requires direct local replay
where applicable. It cannot certify a full journey. No rewriting ITFs.

Proof of reconstruction is by row induction. The initial projections
cover the entire empty image. Unique keys and exact multiplicities rule
out lost, repeated or reordered callbacks. Agreement on common columns
makes their union single valued. Total field coverage makes that union
the complete observed row. Equality with expected fields and the checked
entering image establishes the next prefix. A missing owner observation,
unliftable sequence, unmatched E label or hidden field breaks this proof
at that row. Report partial layer evidence only. Finite replay establishes
this statement only for those traces, never universal native refinement.

Freeze field types, operation dispatch, names, counts and digests before
execution. Strictly decode init and every row, canonical integers, fixed
record membership, enums, ranges and consecutive indices. Reject duplicate
keys, missing or extra fields, rows or traces. Drive only decoded operations
and independent operands with immutable fixture bytes and controlled
barriers. Corrupt each projection, swap slots, truncate prefixes, reorder
events, omit late refusals and alter outputs to require rejection.
Preserve original and minimized failures with seed, row and differing
field. No duplicate reducer, scripted success owner, private engine
entry or production fixture switch. Keep synthetic wire vectors isolated
from Release. Keep session storage alive through callbacks and joins,
copy retained borrows, check allocation, close and cleanup failures,
preserve one allocator and one release and all dependency and safety gates.

Retain [desktopimage.qnt](../../specs/desktopimage.qnt) unchanged with
orderedPrefix, nestedEvidence, handoffEvidence, all 107 directed traces,
1,000 seeded traces at 80 steps, retained 84,620 combined rows, exhaustive
safety, outerFirst, skipAppTicket, reuseAppAcceptance, hashBeforeStaple,
acceptForeignManifest and publishAfterFailure refutations and separate
current replay. Preserve all existing bounds, proofs, mutation controls,
dependency checks before and after, package and importer tests, safety,
sanitizers, check modes, dry goldens, A/B command journeys, source and
mode checks, metadata, custody, fault matrices, independent offline reader
and final integration suite. Review the exact checked revision. No gate
has run for this design. Host evidence, implementation, verification,
replay and release acceptance remain open.
