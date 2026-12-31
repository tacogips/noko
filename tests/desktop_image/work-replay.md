# Independent desktop image work replay

Only W evidence at `0031f15b169ada2d912124c310607a71f65e4475` is approved.
Pin that revision separately from the consumer under review. Follow
[W assurance](../../docs/migration/desktop-image-work-cuts.md#assurance-and-separate-replay)
and [evidence binding](../../docs/migration/desktop-image-evidence-binding.md)
in full. This design adds no authority, active Q, link L or production code.

**Invariant.** The authorized parent history is exactly the prefix actually
appended by delivered posts. At most its next pair can be outstanding.
Physical state can lead that prefix permanently. Stop preserves evidence
and revokes rights. Every compared value needs an independent origin at
its own cut, including on refusals and equal successive images.

## One executable, three distinct claims

Use `tests/desktop_image/work_replay`, standalone Odin package main.
Start with core, base, pinned quint-odin JSON and desktopdelivery (dd).
Add desktopimage (di), its native package (n) and delivery local only
where needed for the Darwin fixture. No production imports back, private
access, new exports, copied owner, CLI integration or changes to
[the E comparator](replay/README.md). Proposed internal signatures follow.

```text
Cursor = (operation, prefix, phase: u8, stopped: bool)
Input = (op: Op, sample: u8)                  // closed literal enum below
Output = (reply, change: u8)
Row = (audit: Cursor, input: Input, state: Cursor, output: Output)
Entry = (name: string, rows, bytes: u64, sha256: [32]u8)
decode_manifest([]u8, []Entry) -> (int, dd.Error)
decode_work([]u8, u64) -> (Row, dd.Error)     // one row, expected index
drive(^Session, Input, ^Operands) -> dd.Error
project_work(^Observed_Cut) -> (Row, dd.Error)
compare_work(^Row, ^Row) -> dd.Error          // expected, actual
```

Use separate invocations `inventory`, `candidate`, eventually `replay`.
Each takes corpus (directed or seeded), independently pinned manifest
digest, manifest and corpus directory. Candidate additionally takes one
reviewed fixture ID and inherited private fixture handles. Validate the
whole inventory before dispatch. Return 2 for invalid input, 1 for a
difference, 3 for missing evidence or unsupported execution. Zero means
only the named gate matched. Inventory and candidate always report
`accepted=false` for W with missing fields, rows and owners enumerated.
Never skip an unavailable required case or count a planned refusal as
a decoder failure. Report first difference by trace, index, cut, occurrence,
field, expected and observed, preserving simultaneous failures.

### 1. Retained input gate

Freeze externally reviewed manifests **before** reading replay inputs.
Use one ASCII LF-terminated line per entry, four tab-separated fields
`ROWS TRACE BYTES SHA256` in that order. TRACE is the exact retained
basename including .itf.json. Pass the first two as the ROWS TRACE pair
under the corresponding held directory. No headers, whitespace variants,
paths, escapes, blank lines, repeated names, case aliases or reordered
entries. Use positive canonical decimal counts and 64 lowercase hex
digits. Bind each manifest digest outside the file to the approved
evidence key, corpus, exact ordered names, totals and independent
field-to-layer and fixture inventory. Never derive expectations from
the directory being checked. Require the 1,062 named _run declarations
with their separate counts and probes, including clean 22/16/27 rows,
and separately all 1,000 retained Rust seed 12345 sequences at 1,024
steps (init plus at most 1,024 transitions). Preserve actual sequence
names, lengths, multiplicities and digests even for identical bytes.
Keep refutations separate. Missing reviewed inventory blocks dispatch.

Use fixed entry capacity per corpus, 255-byte maximum name, 512 bytes
per line and checked totals. Budget trace bytes and JSON depth from
independently frozen maxima covering all originals including metadata.
Check against those limits before allocation or descent. Require exact
directory equality, regular distinct files, no symlinks, held/named
identity and stability, complete bounded reads plus EOF, checked closes
and digest of the very bytes decoded. Revalidate on reuse. Stream one
trace at a time. Do not inherit E's 81-row ceiling or convert ITF.

Reject duplicate decoded keys at every depth, malformed JSON, trailing
data and any wrong shape. Exact root `#meta,vars,states`, file metadata
format ITF and status ok with only nonsemantic provenance allowed in
addition. Require exact ordered vars `audit,input,output,state` against
the originals. States have those four fields plus only `#meta:{index}`
with consecutive canonical JSON integers from zero. Nested records have
exactly the fields above. Use JSON Boolean stopped, literal op string,
and singleton `{"#bigint":"digits"}` for all model integers. Reject signs,
leading zeros except zero itself, coercion, overflow and narrowing before
range checks. Require exact nonempty row count, unique row zero with both
cursors (0,0,0,false), init/0 and output (0,0). Thereafter require
audit equal previous state, stable operation after bind, reply 1..7,
change 0..12 (12 is a forbidden admission to detect), and legal cursors
and letters. Wire validity gives no transition verdict.

### Input domain and independent observations

Operation zero means only the empty cursor. Operations 1/2/3 have
3/2/4 slots. In order, (effect, action) pairs are Produce (8,1) (9,2)
(35,3), Verify (42,2) (45,3), Handoff (49,4) (50,2) (53,3) (57,5).
Actions mean candidate create, work create, work remove, copy create,
exclusive rename. Full prefix permits only phases 0 and 8, shorter
prefixes 0..7. Exclude stopped 1, Move 6 and removal 5. Never index
an absent slot.

Read applicability from entering audit for wire validation and separately
from actual before for replay. Only init at index zero. Only bind while
unbound. Thereafter the following offers include stopped probes. Samples
are numbered from zero in listed order. Zero is always offerable after
binding except for bind and mutate. Without a referent zero is a challenge
with no actual effect. Do not filter a challenge by its success guard.

| Op | Samples and restrictions | Evidence needed for positive progress |
|---|---|---|
| bind | Produce, Verify, Handoff, then those three with bad initial | Actual registration and independent initial P comparison, keep selected operation even on denial |
| pre | exact, other pair, wrong context, veto. Nonzero requires slot | Live 0/1, due interval, matching pair, scope and fresh delivered R6. Count replacement even at 1 |
| poll | preserve, replace (only 1) | Actual poll and supersession, replacement clears pre |
| start | exact, wrong purpose, veto. Nonzero requires slot | Live 1, same unspent origin and barrier. Distinguish spent 2 from absent |
| physical | old, new, occupied, then lost variants. Actual only at 2, exclude 2/5 on removal | Independent namespace and initiated result even after stop, loss fences |
| observe | claims new, old, occupied, mismatch, uncertain. Nonzero only 3..5, exclude 2 on removal | Live 4 and exact presented delta against actual new. Move goes directly to post readiness |
| sync | exact, failed, uncertain. Nonzero only 6 | Live 6 and successful local sync and validation |
| post | exact, missing, veto. Nonzero only 7 | Live 7 and matching fresh delivered post, one append and clear |
| cross | clear, skips due (incomplete 0), outstanding (1..7) | Live 0/8, actual next demand has passed exactly the appended sites |
| freeze | exact, wrong cut, drift | Live full 0, first exact final read. Repeated write at 8 refuses |
| use | exact, drift (only 8) | Live 8, same frozen chain, repeatable |
| mutate | extra only at full 0/8 | Deny before slot lookup, current or IO |
| stop | failure, cancel, restart, loss | Actual interruption and revocation, no rebind |
| contain | observed, uncertain | Only stopped, record separate containment image |
| inspect | read | Actual unchanged retained evidence |
| foreign | unrelated | Refuse without altering winner |

### 2. First native measurement before Q

Use the existing [private copy contract](private-copy-consumer.md) and
[case wire](private-copy-case-wire.md) as precedents for synthetic offline
provision, independent read-only observation and budgets. That wire is
direct case 1 only. Never send an engine or fault case over it. Require
separate reviewed fixture inputs and event plans for these cases. Use
local read-only descriptor observations in the standalone consumer
independent of native readers, with no new exchange. Start the
engine case against `iwc_produce_0_appended_cancel_0293_run` as a
**partial comparison**. Its physical new at index 4 and later cancellation
are useful comparison sites. The trace's post, prefix one and stopped
probes remain unestablished. Never manufacture a shorter passing trace.

Use independently inventoried workspace, store, exclusive P, sentinel,
stage, original baseline, request and policy pins, inert signing inputs
and test grant. Compare n.approval_project to these before constructing
n.Engine_Input. Open n.Source_Walk_Owner with source_walk_open and the
original baseline. Call n.engine_produce(^n.Engine_Input,^n.Engine_Effects)
once. Log callback entry and return separately, including nested currents,
actual boundary, operands, results, raw and normalized errors. Forward
source_walk_read_source at Build_Argv and Source_Recheck, the exact second
pointer to source_walk_copy_source and source_walk_stage_copy at 8.
Check both sources, final continuity checks to the extent observable,
copy and independent walk against the oracle. Keep hidden values open.

Freeze exact callback ordinals from source and fixture sizes before
execution. For the short no-retry case distinguish engine current after
1, entry and completion at 2..8, extra current between copy and walk,
and entry at 9 from all nested checks. At candidate capture bracket
mkdir with the second and third metadata current inside the first
five-sample capture. Synchronously sample P by independent held and
no-follow named reads at both, before SOURCE, after copy, walk, before
cleanup and after close. Require absent then exactly one new empty
0700 candidate named from attempt, matching device, fresh identity,
links and unchanged siblings. Verify the later exact tree and bytes.
These samples bound a change. They cannot count hidden syscalls, expose
the private creation pin or establish the start barrier. In
source_copy_create P sync occurs after descendant creation. It cannot
supply W sync and post before SOURCE.

Require one fixture consume, one inert keychain observation, two reads,
one copy, one walk. Refuse current at Sign_Storage entry with
Refused/Cancelled/None, last Private_Copy, consumed 1. Compare full
n.Engine_Result including di.Row and empty issuance, dispatch, submission,
move and receipt fields. Require one cleanup with exact stopping boundary,
empty set and attachment, source_walk_contain, checked source_walk_close,
preserved originals and sentinel, no work directory and zero later calls.
Fill required unused callbacks with counted failing traps. No tool starts.

Run distinct refusal fixtures with their own first sites and suffixes.
Nil baseline at open gives Authority, empty nonnil Identity, both Refused
before consume. Cancel at engine entry to 8 before copy, require last 7,
cleanup and unchanged P. Preexisting candidate at the outer source_copy_list
check refuses Identity before mkdir, no walk or removal of that name.
This cannot witness physical occupied at a spent call (e.g. 0075).
Keep post-create veto with uncertain ownership separate from clean
containment. Never turn an earlier refusal into the requested later one.

### 3. Full replay remains blocked

Session owns the fixed-address fixture, callbacks and raw ledger. Operands
are the independently prepared n.Engine_Input, authenticated originals
when available, actual prior results and fault site (actor, boundary,
one-based occurrence, purpose, subject and perturbation). Drive takes
only decoded Input and these operands. A physical sample selects a
requested experiment, never its result. Derive actual input again from
the call, fault delivery and measurements. Never pass expected audit,
state, output, counts, verdicts or expected callback results to the driver,
use trace names to supply facts, script successful owners, or implement
writeRow, safe or any hardcoded reducer as the actual machine.

Observed_Cut borrows separately captured before and after operation
records, typed event and callback span, independent namespace snapshots
and residual ledger. Join exactly by trace/index, journey, registration,
generation, attempt, actor/channel, full grant, requested and actual
effect, action, occurrence, subject, purpose, sequence/opcode, subaction,
cut, operands, returns and writes. Require one-to-one ordered coverage
including repeats and zero-write refusals. Missing differs from zero.
Project only complete cuts. Compare init and every field, actual before
against preceding actual after, all unchanged storage and the entire
[evidence dictionary](../../docs/migration/desktop-image-evidence-binding.md#proposed-residual-partition-for-link-l)
on both sides before erasure. Preserve simultaneous defects, first
primary and cleanup, timing, uncertainty, hints and delayed effects.

* Read operation from Registration.G, prefix from actual authorized
  Parents, stopped from recorded fencing. Read phase from actual idle,
  delivered pre, spent flight, recorded old/new/occupied, observed awaiting
  sync, ready for post or frozen (0..8). Stop clears armed pre only,
  retains flight and permits one outstanding result. Read reply from
  local disposition (ready, accepted, refused, failed, unknown, stopped,
  observed, contained). Read change from actual instructions (keep, bind,
  arm, clear, spend, record old/new/occupied, observe, synced, append,
  seal, admit extra). Count writes even on equal values. Neither E status
  nor filesystem presence supplies these fields.
* Compare initial Answer2.parent and each authorized final against both
  routes. Retain count u8 and four zero-tailed deltas of di.Effect,
  action u8, n.Held_Metadata_Pin and before/after n.Held_File_Stamp.
  Preserve complete bindings, slots, stamps, signed times, generation,
  all stat fields except atime, listings and siblings. Require adjacency,
  widened link changes +1/−1/0 for create/remove/rename, only permitted
  size and time changes. Remove original work after confirmed detach and
  teardown. Rename original copy exclusively, compare both edges, root
  ctime exception only at move and unchanged descendants. Freeze post-move
  pins immediately. Keep drift, containment and consumer knowledge separate.
  Private Approval_Parent_Chain and passive Terminal2 cannot witness
  incremental writes. Preserve successful Parents widths 2054/1435/2673.
* Follow [all interruptible joins](../../docs/migration/desktop-image-work-cuts.md#composition-at-interruptible-cuts).
  Hold E request fixed through each interval, compare full E row and Q
  Cursor/Audit/Edge separately. Eight internal words preserve suspended
  flights. Move uses 228–237 once, no local W sync there. Check 58 and
  59 independently. Freeze at 39/46/59, compare Sealed at 56 to Move.before
  and Durable through 61. Require actual send, service, confirmation,
  delivery, closure, post-wait checks and confirmed Retain at their cuts.
  Preserve all polls, epoch, strict deadlines, barriers, sequence 1..65536,
  budgets and loss suffixes. No synthetic rows or hidden independent starts.
* Eventually pass actual Produce.produced to engine_verify, actual
  verified and independent review approval to engine_handoff, actual
  moved and original Handoff input to engine_finish with n.Engine_Launcher.
  Use three fresh W initializations with retained ancestry. Compare all
  62 effects including review, actual child, launcher and receipt cuts.
  engine_prefix reconstruction, engine_class, validate_approval and the
  final returned row cannot witness earlier execution or real review.
  Generic currents lack pair-specific R6 and spend evidence. Work creation
  and removal inside tools, copy and Move ownership, full admission,
  stopped probes and authenticated history remain open. Require standalone
  adversarial edges even where no engine journey issues them. Keep both
  directions for ordinary and each deletion open until witnessed.

## Controls and acceptance

Start with clean 0001 and bad-initial 0002 including refused pre and
inspect. Mutate manifest pin, case, duplicate, omission, extra file,
size, digest, valid truncated prefix, reordered rows, stale index, vars,
status, nested duplicate, extra or absent field, bigint form, Boolean,
each phase/sample boundary and audit linkage. Exercise inner checks
with independently pinned negative fixtures so the hash cannot mask them.
Then change every expected and observed field separately, swap subjects,
drop a refusal, reorder equal currents, duplicate spend or seal, change
only birth, listing or link count, suppress cleanup and falsify new on
old. Require the exact failing layer and first site. Preserve seed,
original ITF and divergence, minimize and replay before and after repair.
Check in only minimized regressions.

Borrow decoded names and rows through comparison only. Keep Open,
projection, baseline, original handles and owner data stable through
close. Copy escaping buffers including write_record before return.
Check sizes, allocations, reserves, short IO, EINTR, sync and close.
Publish once, empty on error, destroy partial owners by pointer with
their original allocator after drain and join. Release workspace before
store. Never unlock inherited descriptions or relock from callbacks.

No checks ran for this design. Coordinator retains complete logs, exits,
input keys and revisions separately for every gate. Preserve W lowering,
exhaustive safe, all ten isolated witnesses and full current replay,
E's six controls and 84,620 rows, all Q inventories, 75 controls,
310/311 and 697/698 expansions, original seeds and bounds. Keep every
proof, comparator, profile and v1, custody, independent reader, mutation,
fault, offline, dry, A/B and operational gate including bounded reads.
Require scoped vets, dependency and importer checks, allocation failures,
fatal bad memory, safety, sanitizers, source and mode gates, independent
review of the checked revision and final integration suite. No new
machine or exact algorithm here. A genuinely unmatched machine requires
reviewed Quint invariant, simulation, exhaustive verification, isolated
refutations and current replay. A new exact algorithm requires a reviewed
Lean theorem and completed proof before code.
