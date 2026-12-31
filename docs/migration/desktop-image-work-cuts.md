# Physical cuts in the desktop image parent

**Invariant.** At every cut the authorized history of the independently held
release parent P is exactly an initial segment of this operation's table.
At most its next row can be in flight. Each start consumes one fresh,
matching current under the actual start barrier. Only a separate successful
post-current for that same flight, after the exact physical change and its
required checks, can append one row. The actual namespace can be ahead of
the authorized history even forever. Stopping preserves both histories and
extinguishes all rights. The final read requires the complete table and
closes P to mutation by this operation.

Design for the [separate physical obligation](desktop-image-evidence-binding.md#separate-open-obligation-for-physical-actions)
only. Call the proposed self-contained model W, file
`specs/desktopimagework.qnt`, module `desktopimagework`. This document
authorizes no code, wire change, extra callback, cleanup privilege or live
operation. E remains [desktopimage](../../specs/desktopimage.qnt).
Q means the [exchange design](desktop-image-approval-protocol.md), whose
source is under separate review. Its proposed source is outside the
inspected HEAD inventory. The addresses below are design addresses.
Require a line-by-line match to the independently reviewed Q source before
crediting any join. No Q verdict or implementation is assumed.

## Nine rows, three independent starts

Use operation codes 1 Produce, 2 Verify, 3 Handoff. Number slots from zero.
Each row below gives the exact `di.Effect` ID, profile 2 action byte, Q
port and the interval **inside** that particular E request. E stays at
the request throughout the interval.

| Operation.slot | Pair | Port | Required left and right neighbors |
|---|---|---|---|
| Produce.0 | 8,1 | P0+ | Private_Copy creates candidate before SOURCE |
| Produce.1 | 9,2 | P0+ | Sign_Storage creates work before tool preparation and held cwd use |
| Produce.2 | 35,3 | P2+ | Detach_Production confirmed and users torn down, remove work before Measure_Final 36 |
| Verify.0 | 42,2 | V+ | Candidate_Records 41 complete, create work before first Candidate_Image tool |
| Verify.1 | 45,3 | V+ | Detach_Candidate confirmed and users torn down, remove before Candidate_Reopen 46 |
| Handoff.0 | 49,4 | H+ | Copy_Records after Candidate read, equality and current, create copy before Copy read |
| Handoff.1 | 50,2 | H+ | Create work before first Copy_Image tool |
| Handoff.2 | 53,3 | H+ | Detach_Copy confirmed and users torn down, remove before Copy_Reopen 54 |
| Handoff.3 | 57,5 | Move | After Seal_Set 56, exclusive rename before Parent_Sync 58 |

Use one private work directory per operation, including all intervening
tools. Before removal require the original subject, exact unmounted
identity, drained and joined users, checked teardown and only inventoried
scratch removed under custody. A detach acknowledgement cannot pay for
removal. A mkdir cannot pay for a launch. No inferred create on first use
or implicit removal in close. Even after a clean work append a subsequent
tool failure leaves the directory physically present unless separately
observed containment changes it. Even after successful removal a lost
observation leaves work physically absent with an incomplete chain.

## Typed boundary and field dictionary

W is a passive projection on observations of the [existing proposed private
API](desktop-image-evidence-binding.md#calls-and-authority). No exported
Odin type or entry point is added. The following signatures specify the
future **replay-only** value interface, in type notation. Use the existing
profile types verbatim. A caret is a call-bounded borrow.

```text
Action = distinct u8                         // 1..5 in table
Pair = (effect: di.Effect, action: Action)
Delta = (pair: Pair, subject: Creation, before: Stat, after: Stat)
ParentChain = (initial: Stat, count: u8, slots: [4]Delta, final: Stat)
Cursor = (operation: int, prefix: int, phase: int, stopped: bool)
Input = (op: str, sample: int)
Output = (reply: int, change: int)
Row = (audit: Cursor, input: Input, state: Cursor, output: Output)
decode_work([]u8, u64) -> (Row, dd.Error)
project_work(^Observed_Cut) -> (Row, dd.Error)
compare_work(^Row, ^Row) -> dd.Error
```

The Quint integers are closed codes below, stored as checked small unsigned
values in replay. Decode one canonical ITF row at the supplied consecutive
index. The two compare operands are expected and actual in that order.
Observed_Cut denotes a join of the actual before and after operation
records, event, independent fixture inputs, physical observer and callback
log at the key below. It must be available independently of the ITF answer.
These signatures describe comparison only. Replay drives the actual
public callers, never a transition implemented in the projector.

* Operation and prefix read the bound Registration.G operation and the
  **authorized** count in Production.parents, Verification.parents or
  Transfer.parents in progress. Read initial from the independently
  authorized Answer2.parent and compare held and no-follow named P at
  entry. Before entry retain the independent input outside W. The empty
  chain has final = initial. After each append final = that after. Four
  fixed slots with unused bytes zero, serialize only count active rows.
  Preserve 2054/1435/2673 byte Parents lengths at success. Keep incomplete
  facts in Operation even when Terminal2 is Incomplete.
* Pending pair is table[operation,prefix] only in flight, never index a
  full or empty-operation table. Bind pre and pending to the actual
  Engine_Boundary, current G, registration, generation, P, role, derived
  name and occurrence. A pending create has an expected slot before it
  has an actual pin. Capture the exclusive empty directory immediately
  with held_metadata_capture_create. Compare the whole Creation
  (Binding run, attempt, request, root, parent, slot, Directory kind,
  device/inode, generation, born and Stamp). Removal uses that operation's
  original work creation. Rename uses Handoff.0's original copy creation
  and approved destination. Never derive a replacement pin from a read.
* Retain every Stat field, id, mode, uid, gid, size, links, modified,
  changed, born, flags and generation, including signed times, nanoseconds
  and valid zero generation. Before equals the preceding authorized final.
  Compare both routes and stats, exact listings, subject and unchanged
  siblings under continuous exclusion. Require directory links +1 for
  creation, −1 for removal, unchanged for rename, with only the permitted
  size, mtime and ctime changes. Check counts without wrap. P has no
  creation pin. Rename requires absent destination, old edge gone, new
  edge exact, original root with only the allowed rename ctime difference
  and unchanged descendants. Freeze both post-move stats immediately.
* Physical means the independent actual namespace at this occurrence.
  Old retains the original edge set, new applies exactly the addressed
  operation, occupied retains the blocking name without replacement.
  For removal preserve absent/wrong/replaced subject as a failed comparison
  with its actual listing, never invent an occupied destination. Unexpected
  changes retain the complete discrepant image and veto. Missing knowledge
  in a consumer is distinct from the observer's fact. Keep both possible
  worlds on loss, never report guessed bytes to the consumer.
* At 39 Candidate.parent equals Produce.final, at 46 the fresh Candidate
  view equals Verify.final with Produce unchanged. Sealed at 56 equals
  the prefix through 53 and Move.before. Move.after equals Handoff.final
  and Durable.parent at 59. Check these on the actual reads and again
  through freeze_terminal2, service_terminal2, closure after wait, retain2,
  view2 and finish including 61. Retain service and post-wait comparisons
  separately. No read refreshes final or any original.
* Keep the [entire residual dictionary](desktop-image-evidence-binding.md#proposed-residual-partition-for-link-l)
  including roots 12, stamps 22, set 23, kind 25, destination 28 and
  separate effect relation. OR simultaneous differences before priority.
  Preserve both operands, bytes, independent timing, pending exchange,
  observations, actual deltas, errors, uncertainty and first differing
  site even when v1 projections agree. Neither a hash nor W's codes
  replace these columns.

Operation owns stable child storage and held originals. Keep owner,
launcher and child copies separate and immutable across transfers.
Copy escaping callback and decode borrows before return or buffer reuse.
Replay owns its fixture and raw event ledger through comparison and join.
Use checked allocation, reserve before transfer, one allocator and release
per owner, clear moved sources, publish only complete values and return
empty on error. Drain and join before freeing callback data. Check sync,
close and cleanup separately. Preserve workspace before store teardown,
no inherited unlock, foreign context and ABI rules. No process pointer,
new import direction, production fixture switch or replay authority.

## Small ordinary relation

Use four mutable records exactly as in Row. Initial audit and state are
(0,0,0,false), input ("init",0), output (0,0). Every other row copies the
old state directly to audit and records all selected inputs. Operation zero
is unbound and confers no right. A successful bind selects one operation
at empty prefix from its independent P. A failed initial comparison stops
that selected operation at zero. There is no rebind. The joined journey
uses three separate initialized traces, retaining prior records outside
each. A restart never initializes a replacement trace for that operation.

| Phase | Meaning at this prefix |
|---|---|
| 0 | Idle, no right, no pending pair |
| 1 | Exact delivered pre, unspent, no flight |
| 2 | Started once, spent, physical result outstanding |
| 3,4,5 | Started, physical old, new, occupied respectively, observation outstanding |
| 6 | Exact new observed, required local sync outstanding |
| 7 | Exact new observed and ready for post |
| 8 | Complete chain frozen at the operation's final read |

Stopped overrides every permission. Clear phase 1 to 0 on veto. Preserve
2 through 8 on stop, including a possible outstanding completion. Failed,
contradictory or uncertain observations retain the physical phase and
write the actual observation to the stopped ledger. No subsequent guard
reads a failed observation as positive. Successful post moves the physical
and observation facts to the immutable prefix. Work presence on the clean
prefix is derivable by scanning the fixed earlier rows. Apply an outstanding
new image once to obtain actual presence. Keep later independent drift and
containment observations separately without editing the recorded outcome.

Use these literal op strings. For each op sample is the zero-based ordinal
in its own list, left to right. An entry denotes the relative input and
the stated copy instruction on the full label. Select only structurally
applicable samples (e.g. actual physical results require a started call).
Offer a premature or duplicate operation with its normal operands as a
challenge even when there is no admissible success. It reports no actual
IO. Keep independent actual late results distinct from challenges.

| op | Samples | Successful rule and observable change |
|---|---|---|
| bind | Produce, Verify, Handoff, then same three with bad initial | Select once as above, bind |
| pre | exact, other pair, wrong context, veto | At idle before end, same next pair and actual interval, live fresh delivered R6 pre, arm 1. Exact replacement of 1 remains 1 with new origin |
| poll | preserve, replace | Preserve pending evidence, drop superseded pre to 0 on replace. No start permit |
| start | exact, wrong purpose, veto | Live matching pre origin, unspent, exact barrier, enter 2, spend |
| physical | old, new, occupied, lost old, lost new, lost occupied | From 2 record 3/4/5 before any veto. Lost variants also stop |
| observe | claims new, reports old, reports occupied, mismatch, uncertain | Only claims new with independently exact delta and phase 4 succeeds. Enter 6 for local sync, 7 for Move |
| sync | exact, failed, uncertain | Only 6 after successful local sync and checks enters 7 |
| post | exact, missing, veto | Only 7 and matching fresh delivered R6 post appends and clears to 0 |
| cross | clear, skips due, outstanding | Check passage of the addressed interval as below, keep |
| freeze | exact, wrong cut, drift | Only idle full prefix and exact final read enters 8, seal |
| use | exact, drift | Only 8 permits positive final use, keep |
| mutate | extra | At full prefix request entry to another P mutation interval, deny even on a frozen chain |
| stop | failure, cancel, restart, loss | Stop at any cut, revoke |
| contain | observed, uncertain | Stopped evidence only, keep authorized image |
| inspect | read | Report actual retained image unchanged |
| foreign | unrelated | Refuse without changing winner |

Reply codes 0..7 are ready, accepted, refused, failed, unknown, stopped,
observed, contained. Change codes 0..12 are keep, bind, arm, clear,
spend, recordOld, recordNew, recordOccupied, observe, synced, append,
seal, admitExtra. AdmitExtra is an erroneous admission observable even
before the extra syscall. Report the actual change on a simultaneous stop,
including a failed bind's selected identity. Clear denotes revocation of
an armed pre. Other revocations follow from stopped. Preserve observations
on failed observe as sample plus unchanged physical phase. For clean
forward rows return accepted. Inspect returns observed, foreign refused.
Contain returns contained or unknown when stopped and refuses otherwise.
An explicit stop gives failed, stopped, stopped, unknown in sample order,
retaining prior uncertainty in the ledger. Known failed sync or reported
old/occupied gives failed, uncertain sync or observation and lost physical
give unknown. Other failed forward checks refuse and fence. Stopped probes
refuse unchanged except inspection, containment, repeated stops and actual
late evidence. Record a late completion from stopped 2 once, still stopped,
observed or unknown on loss. Late reports copy evidence only. No repeated
physical write. These are local W dispositions. Always retain Q and E
dispositions separately, including known denial versus failure and Unknown.

### Exact dispatch and size

Outside init choose only bind when unbound. Thereafter offer all remaining
op families, with the following domain conventions. Use one canonical
premature challenge (sample zero) where an operand has no referent.
Physical samples with actual effects exist only at 2. Else physical zero
means the refused attempted completion. Occupied applies at exclusive
create or rename. Poll replace requires 1, preserve applies elsewhere.
Post missing denotes an offered append without that Reply. Wrong purpose
includes using the tool current, another occurrence, poll or post. At
start distinguish origin present (1 or spent 2) and unused (phase other
than 2) as separate tests. At pre distinguish exact pair from actual
interval, issuer, subject and scope. A pre with only a substituted pair
in an otherwise correct context tests order. A pre with a matching pair
outside the interval tests context. Bind, pre, start and post compare
their own fresh independent samples. No permission carries over post.

Cross is a relative input from the **actual proposed next demand**.
Clear means an unrelated passage before the next interval or after its
authorized post. Skips due means crossing the next required site without
its append (offer at any incomplete idle prefix). Outstanding means
crossing with phase 1..7. Refuse the latter two. Require phase 0 or 8
for clear passage. The exact join also checks the prefix equals the
number of required sites already passed at that demand. Check at the
first dependent subaction, even before E completion. Polling or finishing
the current pair is internal, never a cross. Freeze requires full count,
exact operands and phase in {0,8} with a separate write-once guard
excluding 8. A repeated freeze proposes another write even with identical
bytes. Use is read-only and repeatable at 8. Mutate probes the interval
admission test shared with pre, before slot lookup or any current.
Offer it at full count in 0 and 8, including between last post and
freeze. Its live admission condition is prefix < row count. An erroneous
admission emits admitExtra with unchanged cursor, no slot lookup or
syscall. Earlier unlisted changes use pre other pair or wrong context.
This separation tests the end bound independently of pair equality.

For simultaneous inputs keep independent actual suffixes. Copy any
initiated result first. Loss there uses lost physical, uncertain observation
or sync as applicable. For a concurrent independent veto at a completed
cut keep the observed result and stop before the next forward offer.
At the actual linearization point a veto before spend prevents start,
one after spend retains 2. A veto before append prevents append, one
after it retains the increment. Do not synthesize an intervening right.
Where a single check has several failed primitives encode the isolated
deletable defect only if all other admission tests hold. Otherwise use
the continuing veto class (pre veto, start veto, observe mismatch, post
veto or explicit stop at that site). In particular claims new on old
isolates the image test only with all other evidence checks satisfied
on the **presented** delta. A conflicting listing as well stays vetoed.
Keep exact multiplicity, source sides, observation, first errors and
actual effect in the label. No choice of priority can turn two failures
into one removable check.

The ordinary control bound before edge records is one root, nine
incomplete addresses with at most eight phases each and three complete
addresses with two phases each, doubled for stop except root, at most
157. Exclude impossible combinations by construction (e.g. Move at 6).
There are at most 43 input letters per cursor (49 total, with six reserved for
bind). One deterministic row per entering cursor and letter plus init
bounds distinct ordinary ITF valuations by 6,752. This is an upper bound,
not an explored count. The audit is only the entering cursor. No stored
effect ID, second work bit, independent pending index, Q pc, loop count,
history vector, draw, guide or permanent fault cross-product. Equal
successor cursors with different inputs or outputs remain distinct rows.

For the quotient proof, fix a full entering history. All clean earlier
slots are fixed by that history and prefix. Future tests read only their
equality against the independent operands at the addressed cut. A spent
flight has one subject and one result slot. Phases encode the precise
remaining tests. A stopped observation's details can only be copied,
never authorize anything. Thus for each letter the cursor update and
the instructions on addressed full columns are constant across compatible
residuals. For the inverse take that history, supply its next exact operands,
substitute the named unequal field or veto, realize each physical world
and independently return the named observation. For a challenge submit
the specified operation to the guard without performing it. For late
facts use the same outstanding occurrence. Check re-encoding, all copies
and enabledness in **both** directions at each reachable prefix, for
ordinary and each deletion. Include each fault alone, simultaneous failures
within and across classes, aliases, repeated equal timestamps and equal
v1 bytes with different full pins. A noninvertible class, missing stopped
edge, differing future test or dependence on an erased value blocks
acceptance. Refine under review before claiming coverage.

### Independent safe

Require a total independent case table over audit and input. Check the
entire state and both outputs, including exact unchanged fields on every
refusal. Do not call the writer, inspect its deletion parameter or take
a proposed successor or guard verdict as evidence. Conjoin these checks.

1. Init is unique with both empty images. Check domains, applicable input,
   operation stability, address bounds 0..3, 0..2, 0..4 respectively,
   phase legality, audit linkage to the preceding actual state in replay
   and direct old-variable binding in source. No synthetic initialized
   permission. Prefix never decreases or skips.
2. Arm implies the next exact pair in the matching interval. Spend
   implies live unspent 1 and exact purpose. No spend from 0, no second
   spend from 2. Physical recording requires 2 and agrees with the
   independent image including lost outcomes. No change to prefix there.
3. Successful observation implies prior 4, claims new and exact evidence.
   Sync requires 6. Append iff live 7 and exact post, increments once,
   writes that same delta, clears flight and leaves no pre. Check both
   directions including positive outputs, preventing vacuous refusal.
4. No crossing a due or pending site. Seal iff full, idle, live and exact
   at its cut, once. Positive use requires frozen, live and equal.
   No extra admission, second seal, altered prefix or mutation after
   freeze. Preserve actual externally observed drift as failure evidence.
5. Every veto consumes outstanding permission. Stopped is absorbing for
   authority, including after restart, late delivery or containment.
   Preserve the physical and observation ledger, including delayed
   resolution of 2. Neither containment nor a fresh-looking post promotes.
   Check actual write and spend instructions independently of state
   equality. Inspect and unrelated traffic preserve the winner.

## Composition at interruptible cuts

Join on trace and within-trace ordinal, journey, operation, generation,
attempt, actual actor, registered channel, G, exact requested and actual
effect, pair, occurrence, subject, purpose, sequence, opcode, subaction,
cut, operands, outputs and actual delta wherever shared. Compare before
erasing IDs even within a plus port. Retain the full E tuple
(op,input,s,reply,requested), Q Cursor, Audit, Edge and exact residuals.
Keep W's own typed row. Private progress preserves the other coordinates
without inserting ITF rows. W never chooses E's frontier or Q's positive
response.

| W cut | Required synchronization |
|---|---|
| bind | Match the actual independent P and registration at admission. Before any pair require the corresponding confirmed grant use and Q consumption. No W effect follows a failed admission |
| pre | For the eight non-rename rows use Q's nonrecursive internal word at the actual return pc in P0+ 20–28, P2+ 96–104, V+ 153–161 or H+ 219–227. Enter on internal R6 send. Service alone leaves W unarmed. Only accepted delivery arms |
| start, physical, observe | Join the distinct internal start, physical and observation with the same suspended outer flight. Preserve outer carry through internal work and polls. A lost or vetoed cut stops W with the actual image, even if Q clears carry |
| sync, post | Preserve local validation and required sync before internal post. Project local sync evidence at its actual cut with Q held at the internal observation/post boundary. Join post send and service without increment, append on matching live delivery only. Return to the interrupted instruction without transferable permission |
| Handoff.3 | Use Q 228–230 pre, 231 start, 232 physical, 233 observation, 234–236 post and 237 advance exactly once. No internal word for rename. At 233 freeze actual post-move pins. At 236 append the authorized rename delta. Separate 238–247 including 241 start, 242 physical, 243 observation checks and syncs P. No durable claim before that whole block and 248–257 including fresh reopen |
| cross, freeze, use | Check first dependent demand and every E complete/Q advance or stay. Freeze on exact observation at 39, 46, 59 (Q 110, 167, 253), require remaining post and advance independently. Gate each positive Terminal, service, confirmation, delivery, retention and downstream use by the same complete frozen chain |
| stop, inspect, contain, foreign | Match actual Q veto, invalidation, restart, loss, late evidence or refusal and E interruption where represented. Keep actual invoked versus uninvoked, reason, cleanup, custody, mounts, hints and uncertainty. Private stop can leave E suspended permanently |

The local sync row records the required check, never grants an independent
start. Keep any required separate current, actual start, completion and
observation of sync or other subwork in the exact inventory. Require
ordinary Q membership for each such start. In particular do not nest an
internal word, assume a syscall is atomic with observing it, or hide a
new authorized action in a private stutter. If the actual sync cannot
refine the same already-started operation, or a separate pre-append sync
is required at 57 beyond Move's own checks, the join is open for separate
review. Never borrow 58 to authorize 57, skip required sync or count 58
twice. A failure at 58 keeps the actual rename and its authorized row
but forbids durable success.

At every send, service, delivery, local cut and gap allow all applicable
Q interruptions. Pending pre has no W right, pending post retains the
flight. Successful repeat replaces only its own permission. A poll
superseding a pre rewinds to fresh pre. Preserve Q's renewed post
requirement after poll and any outer recheck before advance. Rechecking
an already appended occurrence cannot append twice. A further tool,
detach, observation or outer post failure stops even at idle after append.
A foreign contender leaves the winner unchanged. A winning stream fault
fences. Record any already initiated result on loss, including a late
physical observation after restart, without running new IO. Negative
reporting, mandatory teardown and bounded authorized containment leave
the authorized prefix untouched. Preserve possible move and quarantine,
burns, exclusions, reservations, permanent history and first primary and
cleanup independently. No successor before clean confirmed Retain.

Apply unchanged clock and budget rules at every actual use. Keep authenticated
epoch and positive nondecreasing local histories, fresh owner samples,
`0 < prior.high <= before.high <= owner.high <= after.high < G.deadline <= R.overall_deadline`
and independently after below R, checked raw widths, no rewind or epoch
translation. Recheck lease, scope, network, review, cancellation and both
limits through use, confirmation and delivery. Equality at either expiry
vetoes. Compare historical grants unchanged under a fresh live current G.
No extension for review, restart, cleanup or nested work. Preserve one
pending exchange, sequence 1..65536 without wrap, all required polls,
timeouts and original legal input sizes. Charge every added exchange.
The [long-read and budget gap](desktop-image-evidence-binding.md#long-reads-remain-blocked)
stays open.

Induct on joined prefixes. Empty P agrees independently at each authorized
entry. In an interval only the matching delivery, spend, actual result,
observation, required checks and post can extend that base. Between them
E is fixed and Q's own pending stages still apply. Cross prevents passing
the site until the row is complete. Conversely expand each clean interval
by its word, preserving exact return, before continuing the original
outer path. At each interruption truncate at the actual cut, keep all
physical suffixes, stop and project only present component edges. This
gives component prefixes by deletion of private stutters. Require actual
constructive inverse paths for all applicable joins, including refusals
and losses, under [link L](desktop-image-approval-protocol.md#exact-composition-and-scope-of-the-proof).
Standalone adversarial edges remain mandatory even if no engine journey
can issue them. Missing ordinary membership, a new interruptible action,
or a discrepancy in a single deletion leaves the corresponding claim open.
Three independent safety results alone cannot establish this link.

## Ordinary witnesses and isolated deletions

Name each concrete directed declaration
`iwc_<operation>_<slot>_<cut>_<case>_<ordinal>_run` using lowercase
distinct stems even after case folding. Freeze an independent manifest of
declarations, exact inputs, expected counts, changed and unchanged outputs
and probes before execution. No conditional success on an unreached site.
Use ordinary init, then, expect and explicit positive bounded repetitions.
Assert safe and immediate observations at each cut, including the first
failure, then try the prohibited successor and inspect. Every directed
input must occur in ordinary step.

Define C as pre exact, start exact, physical new, observe claims new,
sync exact, post exact. M omits sync. Clean runs after init are bind
Produce C C C freeze use, bind Verify C C freeze use and bind Handoff
C C C M freeze use. These cost 21, 15 and 26 transitions respectively,
22, 16 and 27 rows. Require each in full. Prefix before slot i costs
1 + 6i. Count a replacement through its ordinal, insertion as one extra,
each probe as one, plus init. Cross clear, polls, outer work and actual
callback ordinals have their own expanded inventories. A full clean
Q internal word with physical costs 3+1+1+1+3 = 9 Q edges. Count eight
such words once in an expanded join, plus every separately required
check, resumption and local cut at its own layer. Never add M to Q again.

Require these additional directed families.

* For every slot substitute earlier, later, duplicate, foreign, wrong
  action, wrong exact effect in the same port, wrong interval, subject,
  before, after, listing, link, stamp and destination where applicable.
  Include skipped work removal, wrong original create and changed parent
  between reads. Attempt cross and early freeze at every shorter prefix
  and every flight phase. Check clear cross before and after the interval.
* At each slot omit pre, replace pre, poll it away, offer stale pre,
  tool or detach permission, double start, observe before physical,
  duplicate completion, false observation on old and occupied, mismatch
  on new, sync failure and uncertainty where due, missing or failed post,
  double post and use of post for the next start. Exercise exact repeated
  checks and polls with each suspended image. Include each bad initial.
* At every gap before and after each letter (including bind's selected
  empty prefix through use) insert failure, cancellation, loss and restart
  independently. Include stopped 2 followed by each possible late result
  and repeated evidence. For every pair show loss before change with old
  retained, after change with new retained, each applicable occupied
  refusal, loss on the physical edge, then uncertain observation, loss
  after observation, sync and post separately. Check prefix, actual
  presence, spent status and no retry after containment. In all three
  operations fail the first tool after mkdir and interrupt after removal
  before observation, before post and after post. Include failure after
  confirmed detach before removal. Preserve possible rename on loss.
* At full prefix probe extra mutation, repeat freeze, drift only at
  service or only after wait, delayed and crossed uses after stop.
  Exercise each stopped disposition, inspect, unrelated contender,
  known and uncertain containment. Require an ordinary representative
  for every applicable input class and each guided prefix below.
* In paired traces expand every R into send, service and delivery.
  Interrupt on both sides of each, including first current after previous
  post, sequence tail and exhaustion, rollback, epoch change, deadline
  minus one, equality and beyond at both limits, valid Verify after old
  G expiry, lease loss, revocation and stream failure. Check separate
  outer flight before and after internal work, occupied destination,
  parent sync failure and durable drift. Use both attempts, all winner
  combinations, both submission ID orders and all exact 62 effects.

Use one writer F(old,input,deletion) and one shared finite selection.
Nullary step deletes nothing. Each nullary action below removes **only**
the specified conjunct at its site. The guide is an input preference
independent of the deletion. All witnesses start with ordinary bind
Produce (B). Numbers count transitions including the differing one.
Default inputs are exact, physical new and observe claims new.

| Step | Ordinary prefix then discriminating offer | Sole missing test and required erroneous output |
|---|---|---|
| workOrder | B, pre other pair (offer 9,2 at 8), 2 | Next pair equality at arm, grants phase 1 |
| workCurrent | B, start, 2 | Pre origin present at spend, enters 2 from 0 |
| workSingleSpend | B, pre, start, start, 4 | Origin unused at spend, emits spend again even though state remains 2 |
| workPhysical | B, pre, start, physical old, observe claims new, 5 | Recorded image is new among physical phases, accepts observation and enters 6 |
| workPost | B, first five letters of C, post missing, 7 | Matching post delivered at append, increments without delivery |
| workFreeze | B C C C freeze, mutate extra, 21 | Mutation interval still available (prefix below count), emits admitExtra after freeze |
| workReseal | B C C C freeze, freeze, 21 | Final image still writable at seal, emits a second seal |
| workStop | B, stop cancel, pre, 3 | Not stopped at arm, emits arm after cancellation |
| workComplete | B, freeze, 2 | Full count at final read, seals empty prefix |
| workCross | B, cross skips due, 2 | No due site skipped on idle crossing, accepts passage |

For workOrder keep the actual enclosing demand and current context fixed,
vary the proposed pair alone. For workCurrent supply matching live barrier
operands without a token. For workSingleSpend use the same origin and
actual second start request. Check spend output independently of cursor.
For workPhysical keep a completed result and independently presented
otherwise valid claim. For workPost hold every other check including
scope. For workStop test the stopped bit at the pre admission itself,
before generic stopped refusal for other ops. Preserve stopped on the bad
arm. For workCross keep idle and supply the actual dependent demand.
Ordinary counterparts must withhold that output and fence or remain
stopped. No duplicate phase, stop or dispatch guard may mask the selected
test. Require the corresponding independent safe clause to fail on that
edge, even if another safety consequence also fails there. Continue
ordinary probes separately. No deletion in E or Q can substitute.

Use a finite draw 0..63, zero choosing every applicable input by a
nonempty finite oneOf, otherwise preferring the clean letter or the
named guide. Prefer Produce for these controls. Ordinary may select all
three clean binds. At stopped idle Produce prefer pre for workStop, at
first spent phase prefer start for workSingleSpend, at first physical
choice prefer old for workPhysical and then claims new. At frozen Produce
prefer mutate extra for workFreeze and repeat freeze for workReseal.
Other guides replace the specified
letter at the listed cursor. Use inspect as total fallback after terminal
use (repeated exact use is also safe). Check preference membership at
every cursor. The zero branch must retain identical support for every
action. No guide state, path constraint, assumed success, disabled
refusal, different init, fixed successor or safe guard. Inspect the
actual first divergence and ordinary sibling on identical operands.

## Assurance and separate replay

Only after independent design review propose W source alone. Follow
[pre-state binding](desktop-image-prestate.md), [source encoding](veil-source-encoding.md)
and [compiler limits](veil-compilation-limits.md). Use small named
records, total first-order scalar cases, explicit finite choices, unique
fresh locals and one simultaneous assignment with bare bound RHS values.
Bind old cursor and all proposed values before any write. No init read
of mutable state, recursive generators, partial indexing, cross-write
dependencies, shadowing, unsupported Rust draws or extra constraints.
Compare Rust and raw lowered successors against hand rows at distinct
prefixes, old/new physical loss, overwrite, repeated spend and post clear.
Inspect choice order, target expansion, old aliases, unique separate
raven_inv1 and raven_defined selectors and definedness on unsuccessful
choices. Reject compiler diagnostics even with a displayed state count.

Coordinator only, future commands via `python3 -B scripts/migration/formal.py`
with the following distinct argument vectors. Check `raven veil install --check`
readiness first. Substitute the W path for M, distinct private retained
directories under .raven for D and S, and each of the ten nullary names
for T, one invocation apiece.

```text
raven quint check M
quint test M --backend rust --match '_run$' --seed 12345 --out-itf 'D/{test}.itf.json'
quint run M --backend rust --invariant safe --seed 12345 --max-samples 1000 --max-steps 1024 --n-traces 1000 --out-itf 'S/{seq}.itf.json'
raven quint verify M --invariant safe
raven quint refute M safe --step T --seed 42 --sim-samples 20000 --sim-steps 1024
```

Require complete directed inventory, successful assertions and 1,000
seeded traces. Require error-free exit zero, positive explored count,
default unbounded exhaustive compiled Veil termination and exactly holds
safe on ordinary step. For each control require Rust first, exit zero,
exactly violated safe and the intended witness. Opposite verdict, usage,
exit 3, undefinedness, missing witness or unexpected first failure cannot
pass. No backend override, cutoff, converted corpus or private checker.
Retain command, revision, model and transitive import hashes, options,
pins, tool versions, Raven commit, engine, bounds, counts, seeds, trace
digests, complete stdout/stderr log paths and final exit statuses.
Reuse only identical intact passes under existing freshness rules.
Changed covered inputs, failed or incomplete evidence require fresh
checks. Preserve mandatory fresh modes and preview expiry on gitlink
update. Consult search history, two heavy jobs globally, long jobs last,
180 seconds per search unless justified and recorded beforehand. No
identical timeout repeat. One isolated retry after system kill. Java only
after recorded native no verdict for one named model with reason and
immediate teardown. Missing readiness, partial logs, conflicting results
or failed teardown leave the gate open.

Freeze independent trace names, counts, digests and field-to-layer
inventories before current replay. Use the [ROWS TRACE precedent](../../tests/desktop_image/replay/README.md)
in a separate future W consumer. Reject duplicate keys, missing or extra
fields, noncanonical integers, bad status, invalid ranges, stale indices,
truncated or extra rows and mismatched inventories. Compare init and
every transition including refusals. Drive only decoded inputs and
independent fixture operands through actual engine_produce, engine_verify,
review, engine_handoff and engine_finish callers and their actual owner,
child and launcher boundaries when available. Compare every actual
callback in order, before against preceding actual after, all W fields,
the entire residual ledger, independent namespace observations, E and Q
rows and unchanged storage. Count repeated callbacks and actual writes
even on equal images. Pass observed values across layers. Never populate
actuals from expectations or duplicate the reducer. Corrupt each field,
swap subjects, reorder callbacks, omit a refusal and truncate a trace to
require detection. Preserve seed, first difference and original failing
ITF, minimize and replay before and after correction, checking in only
a minimized regression under tests. Unavailable consumers, unmatched
edges and unobserved facts remain open. Replay covers only those traces.

Keep [all E and Q gates](desktop-image-approval-protocol.md#coordinator-acceptance-and-subsequent-replay)
unchanged, including E orderedPrefix, nestedEvidence, handoffEvidence,
107 directed and 1,000 seeded at 80 steps, 84,620 retained rows, outerFirst,
skipAppTicket, reuseAppAcceptance, hashBeforeStaple, acceptForeignManifest
and publishAfterFailure. Preserve Q's entire named directed inventory,
75 controls, 310/311 and 697/698 skeletons, seeds, 1024 bound, fill
expansions, all exact multiplicities and separate current replays. Keep
all profile, v1, independent reader, metadata, custody, fault, mutation,
offline, dry and A/B journey gates. No new exact algorithm. A genuinely
new one needs its reviewed Lean theorem and completed proof before code.
Any further unmatched state machine needs its own reviewed invariant,
simulation, exhaustive check, isolated refutations and current replay.

No verification ran for this design. W review and formal evidence, Q
review and verdict, L, current native replay, authenticated host custody,
storage, clock, barriers, bounded IO and implementation remain open.
Require independent review of the exact checked revision. Preserve scoped
native checks, changed and importer tests, package and dependency checks
before and after, safety, sanitizers, source and mode checks and the full
suite once at final integration. No release acceptance follows here.
