# Overlap 109 · Which Run can publish?

## Decision requested from the owner

**Proposed, unapproved. Historical durable correspondence remains failed
and blocks closure.** Adopt the two existing successor rules as the
contracts for their respective starts. Require complete native policy
comparison under `init`, complete durable comparison under `physicalInit`,
and retain the strict same-history store comparison under **both**.
Record all 56 first discrepancies permanently as negative regressions.
Keep the original universal durable claim on the ledger as contradicted.
Only an explicit owner disposition of that exact claim and independent
review can change its scope. Even then its result remains failure. No
other store requirement moves with it. If universal agreement is retained,
stop acceptance at the counterexample. Require a separately reviewed
contract resolution before any dependent adapter work.

This is the documents-only first unit from
`review-desk-historical-transcripts.json`. The [case ledger](deskproof-overlap-results.md)
identifies every affected row. The earlier investigation below records
the original requirements. The five additions and three extra assertions
described there are now in the source and remain mandatory.

The distinction follows from `startHistory`, `reserve` and `runSuccessor`
in tests/deskproof/overlap.qnt. The start fixes lockedWriter for the whole
word. Both starts ask H, report P and predict W. Only the historical
state uses H to append. Only a successful guarded W can publish in the
offline store. In particular [the base design](deskproof.md) and
[the repair](deskproof-repair.md#overlap) require refusal on a selection
change even when P reserves. The writer in instancehost/run_darwin.odin
checks authority before concurrent policy. Matching the ordinal alone
cannot confer consent. The historical assertion that an eligible B
record exists and the locked refusal of the A review are both meaningful.
Equating their successors requires simultaneously keeping and consuming
session 1. Preserve the model and writer unchanged.

## Smallest subsequent comparison

1. After decision and review, first isolate strict accounting in
   tests/deskproof/check.py and test_check.py only. Keep the existing
   scopes, limits, path and byte seals, build closure, separate homes,
   process records, cleanup and exact stream checks. Obtain all products
   and the original ordered plan and transcripts by the pins in the
   results ledger. Validate generation and each indexed input before
   starting. Derive the first divergent edge from the base and the
   action sequence independently of expected verdicts and native exits.
   At the first such edge next is still 1, no session has been appended,
   a single freeze has captured the other selection and arg is 1.
   Before any append only Reload can change selection. After an append
   next never returns to 1. Thus a scan of the empty prefix suffices
   for this prediction, checking legal actions and stopping prediction
   at the first fresh or matching winning Run. Validate the entire
   input separately. Require equality with every recorded triple.
   Preserve the unfiltered invocation in its original order and run
   every file alone even when the batch stops. Report both verdicts.
   Reproduction alone completes no suffix.
2. Separately review an additive test in tests/deskproof/replay/overlap/
   only. Use the existing wire decoder, fixture mapping and production
   decision functions. No public API, production option, new package,
   scheduler or change to strict walk. One private test entry per sealed
   pair, invoked separately from the strict consumer. The smallest new
   coverage set is all 56 complete words from zero, including the 56
   failed edges and 2,931 later rows. Retain all 944 complete strict
   comparisons and require complete policy checks there too. Run the
   same policy check on all 1,000 for a uniform ledger. Keep the second
   raw 109 as a separate provenance control.

Proposed package-private Odin signatures use the existing wire types.
The coordinator binds the paths and digests externally before decoding.

```odin
Choice :: struct {op: Op, target, arg: u64, derived_next: bool}
Coverage :: struct {policy, paired: int}
choice_of :: proc(s: Site, input: Input) -> (choice: Choice, ok: bool)
policy_step :: proc(s: Site, fixture: ^Store, prior: State, input: Input) -> (actual: State, ok: bool)
compare_policy :: proc(s: Site, fixture: ^Store, historical: []State) -> (rows: int, ok: bool)
compare_pair :: proc(s: Site, historical, physical: []State) -> (coverage: Coverage, ok: bool)
```

* Start policy comparison with independently constructed BASE_PROJECTION,
  noAdmission and init(0,0) with before equal to base, all verdicts and
  effects None and all flags false. Compare row zero. For each
  next row pass only decoded Input and the previous **computed** value.
  Validate guards and widths before indexing. Rebuild x.Context, target,
  held and x.Cohort from ordered records using x.cohort_add, checking
  membership and both digest mappings independently. Use run_queries
  and check_run_queries for H and P, x.decide_overlap in Future_Reload,
  x.decide for targets as in visit_change, and existing probe and real
  slot controls. Capture once from the computed preimage. Derive the
  abstract writer prediction from full tuple equality and P. Use the
  bounded in-memory key view of the computed records with production
  host.decision_context, host.desktop_matches and host.active_cohort.
  Check root, key, liveness, serial, consistency, sessions and count
  separately as in the locked guard. Label this
  as a prediction only. No call to run_desktop on an invented history.
  Apply full returned records via append_projection, selection or targeted
  update and refold. Preserve signals, identities, labels and peers.
  Compare every field in the observable ledger below, including untouched
  fields, flags and repeated events. Never seed the next step with ITF c.
  This checks actual policy on every later preimage even when that
  preimage is unreachable in the original store.
* For each divergent history obtain a separately sealed, model-derived
  physicalInit companion from the **same choices**, from row zero.
  Require independent generation evidence under the unchanged relation
  before native replay. Follow the paired 109 precedent in the receipt.
  Recover its driver and extension by digest for review. Bind each
  proposed witness to physicalInit followed by the exact sequence of
  existing actions with explicit arguments. Require that every edge
  belongs to step and check all four assertions at every index. Keep
  these supplemental witnesses outside original discovery inventories.
  choice_of preserves all operands except that a fresh Run's target is
  derived from that history's next (canonical choice target zero,
  derived_next true). Check the raw target in each history before
  normalizing. Frozen target stays captured. Compare indices, lengths,
  enabledness and choices one for one. Record every raw operand and
  state delta by field, including mode, and distinguish exact operands
  from paired choices. Require the original exact-operand comparison
  separately. A changed target leaves exact equality unresolved.
  A disabled edge or missing companion leaves that pair open with the
  exact row and remaining range. Never truncate, skip or substitute.
* Pass the complete companion to unchanged replay with physical=true
  on its own fresh store. Require every locked observation, refusal
  image, callback and durable successor through the final row and
  teardown. Preserve the recursive pre-Start suffix check. Neither
  policy predictions nor a regenerated physical ITF count as native
  observations. Join the two results by producer, digest, index and
  row. Report strict, policy, paired durable and exact-word outcomes
  separately even after reconvergence. Only complete success yields
  Coverage{61,61} for a random pair. Never add paired counts to the
  independent 61,000 physical rows or the old strict totals.

For the first implementation use the existing overlap test binary
with a single named test per isolated invocation. The external plan
binds one historical path and, for pair checks, one physical path.
Require exact file seals and row counts before passing borrowed arrays.
Emit one ordered record per checked index with both input identities,
comparison kind, expected and observed values for each difference,
and completion status. Derive physical completion from successful
strict traversal and cleanup of the entire companion. On failure keep
the first diagnostic and withhold unobserved rows. Refuse partial,
duplicate, unexpected or missing records. Keep these streams separate
from every existing strict command.

Site borrows its path and first-failure sink. The caller owns decoded
arrays and arena through synchronous comparison and all callbacks.
State, Choice and Coverage are bounded values. The policy fixture owns
its root and plans, borrowed read-only for mapping. It never publishes
abstract records. Each durable replay owns its own store, images and
private directory through checked close. Preserve callback lifetimes,
release each image once, check allocation, I/O and cleanup errors before
publishing success. Return zero values and false on failure, with the
first specific diagnostic retained separately. No threads or retained
row pointers.

Require refusal tests for reordered or omitted pairs, changed target,
mode, guard, digest, callback, earlier failure, extra output, false
success, truncated tail, and individual corruption at the failed row,
first suffix row and row 60. Include a late peer or label mutation
in an otherwise valid history. Restore each clean control. Missing
generation support for a prescribed word requires a separately reviewed
additive witness plan before proceeding. No new transition system or
exact algorithm is proposed. These are observations of existing
relations. A genuinely new machine requires its own reviewed Quint
invariant, simulation and model check first. A new exact algorithm
requires its own Lean statement and proof first. Neither replaces any
existing obligation below.

## Invariant and disposition

Under one key lock, every durable Run append requires the exact reviewed
authority and a successful live decision. It adds exactly the current next
session, Starting, with the current revision and selected digest pair,
retains all peers and advances next exactly once. A stale review leaves
the entire image and authority unchanged and reaches no fit, prepare,
publication or create. A policy answer alone grants no write. An equal
Reload leaves the selection, serial and outstanding review unchanged.

Keep both relations. [The base contract](deskproof.md)
explicitly preserves the historical abstract successor under `init`.
[The repair](deskproof-repair.md#overlap) requires the physical successor
under `physicalInit` to follow the writer. The model already distinguishes
these. There is a specification error **if** the historical successor is
required to be the durable result of that same frozen request. That is
exactly the invalid coupling exposed by replay. There is no evidence here
of a faulty production refusal or a faulty physical transition. Preserve
the failure. No one-store implementation can satisfy both postconditions.
**Proposed amendment · no verdict.** This proposal grants no scope change
or acceptance. Both review findings concern replay accounting. Correct
model semantics only for a proved contract error, with independent source
evidence, a distinguishing word, owner adjudication, separate review and
old/new verification under identical obligations. None is established here.

## Evidence at 710cbed67ab05985f2b86b41ac949b4079597e2f

Local inputs under `.riela/incoming/`, SHA-256, inspected as data only

| Input | Digest |
| --- | --- |
| 109.itf.json | 07a98633198cea665b4b8ed4602012f7db933e438e250db689217b45382d5e7a |
| deskrun8.log | 5df8b89abba0140b7f5f06fa272dc81a97b911605faa3d9a2f3401f5564d47f0 |
| formal-desk-overlap-fix9.json | 39fff3355c898f20ba23f78416c4cbdd9b46089fd2089c814cbb3bf19ee47cf2 |

The log reports 11 named words (103 rows), then sim/109 step 12,
`run.abstract_native_correspondence expected=Reserve actual=Stale`.
The prior report's trace digest agrees. Its log digest
`4a3b164b083bfc74a63ad33a3727c40aeb9367c15a76589ab5c9e49e7e6911a0`
differs. Recover both originals and their provenance. The supplied log
does not establish complete process exits, model identity or a current pass.
The local model digest is
`9d4c39914c138b0d56c9413c3728ef5c58fb5013be70a1166caab4d657b3e990`.
Bind generation to its actual inputs separately. The local regression
is in 93ca08e2. The earlier report's type check does not establish runtime
behavior.

The ITF has 61 states indexed from zero. The exact prefix follows, with
operands in target, arg order.

| Index | Operation | Consequence |
| --- | --- | --- |
| 0–2 | init(0,0), probe(1,3), slotProbe(2,0) | A, stale precedence probe, eligible policy with Pending physical slot. No append. |
| 3 | freezeTwo(1,0) | Save A once, row 1, selectedRev 1, next 1, sessions [], count 0. |
| 4–6 | Settle(3,2), Cancel(4,0) twice | Missing targets, same store. |
| 7 | Reload(2,0) | Select B at the same revision. |
| 8–11 | Reload(2,0), Cancel(4,0), Cancel(2,0), Reload(2,0) | Both equal B reloads return None/None, both targets missing. |
| 12 | Run(1,1) | Submit the saved A review, still requesting 1. |

State 11's c equals 12's last.before. Both authorized and live are true,
row, selectedRev and nextId are 1, selected is 2, rows empty, count and
held zero. Frozen remains 1 with the entire step 3 tuple. lockedWriter,
fullSeen and raceSeen remain false. At 12 reason None, effect Reserve,
first false, physical None, policy Reserve, writer Stale, fit, prepare,
reserved and create all false. The historical c adds
`(id=1, revision=1, plan=2, instance=12, grant=22, phase=Starting, retired=false, label=0)`,
count and held 1, nextId 2. The physical store must still equal step 11.
The diagnostic compares two verdicts to explain this impossible successor.
It does **not** mean the ITF expected writer Reserve.

## Independent authority and serial evidence

* [Desktop runtime](desktop-runtime.md) lines 355–387 and
  [local execution](noko-local-instance-execution.md) lines 72–92
  separate birth, row revision, selection and admission ordinal. Later
  explicit Reload may replace both digests at unchanged row revision.
  Equal applied selection returns itself with no effect. Starting blocks
  even equal Reload. Keep preview, grant, source and access checks.
* In odin/instanceexecution/decision.odin:121–143 canonical serial
  `decide` refuses Run and Reload with any held reservation. Preserve
  `execution_one_reservation_per_key` across Starting, Running and
  Cancelling and `execution_first_selection_must_match_birth` including
  equal retry. With no held row the serial sequence freeze A, select B,
  equal B, Run on live B gives the same eligible B record. Freeze itself
  consumes no serial. Only explicit modes in overlap.odin:14–49 use the
  full active fold and permit overlap. Neither pure API takes frozen
  selection consent. Never clear held to emulate eligibility.
* odin/instances/execution_darwin.odin:102–168,349–372 reads the global
  sessions counter under lock, initially next 1, then last + 1 or exhausted
  zero. Select writes selection only. None and Signal bypass publication.
  Reserve inserts the execution and advances the counter. Neither active
  count nor selection revision supplies the serial. Contiguous IDs apply
  to this isolated one-key history. Keep Reload admission number zero and
  both original and replacement pairs as in
  odin/desktopjobs/admission_darwin_test.odin.
* odin/cmd/noko/instance_execution_darwin.odin:617–624 passes the reviewed
  binding, next and ordered cohort. odin/instancehost/desktop_darwin.odin:7–56
  and run_darwin.odin:212–272,380–420 require pinned root and liveness,
  profile/scope/identity lookup, live birth, row, complete selection
  (presence, revision, both digests), next, exact sessions and count and
  consistency. The preliminary default decision cannot bypass that guard.
  Selection alone differs here. Stale returns an empty Change before the
  concurrent decision, fit or prepare. On success prepare precedes commit,
  reserved follows commit before mkdir, then Create, then the pre-Start cut.
  Keep the earlier Denied and later interruption paths distinct.
* In tests/deskproof/replay/overlap, store_darwin.odin observes both
  digests and actual source under lock. `visit_change` uses Future_Reload
  and `change` checks the returned selection even for an equal retry.
  This exercises the store and policy boundary only. It cannot certify
  the whole command's preview. `overlap_recorded_109_same_next_requires_the_live_selection`
  compares the full live guard to the saved one with only selection
  substituted **for comparison**, checks both equal decisions, Stale,
  unchanged bytes/inode and projection, then a separate fresh B success.
  Require per-reload image checks too. The fresh B request is a control,
  never a repair of the frozen request.

## Exact separation and proposed amendment

In overlap.qnt:46–107 let H be query on the original requested serial,
P the live query on current next, and W the guarded decision. H checks
serial mismatch only after eligibility. W checks the full captured tuple
first for frozen input, otherwise uses current authority. In the modeled
valid fixture W is Stale on mismatch and P otherwise. The fixed key, root,
birth, liveness and digest mapping must be independently checked natively.
Keep `last.reason/effect` from H even in physical histories.

For review, specify the exact successor law in addition to unchanged
`safe`. Let append(C) preserve every old row and all unrelated fields,
add entry(nextId,row,selected,Starting), increment nextId and refold active
count and held. From the same preimage the historical successor equals
append(C) iff H is Reserve, otherwise C. The physical successor equals
append(C) iff W is Reserve in the successful offline fixture, otherwise C.
Every physical callback bit must independently agree with that success.
All four historical bits remain false by the original observation scope.
Check this law independently from the transition's advance variable,
including exact unchanged frozen data and exact event derivation.

W Reserve implies H Reserve by equality of the requested serial. In
reachable persistent states freeze is possible only at next 1 with no
rows. A subsequent append permanently changes next. Thus H Reserve with
W Stale requires frozen input, unchanged next and a different current
selection in this domain. Busy at three and stale next after a winner
give other decision differences without this successor difference.
Repeated equal Reload cannot create or heal a mismatch. Compare actual
values on return to A under this guard, without inventing a generation or
relaxing stronger owner or ticket checks elsewhere.

The smallest semantics-preserving correction is to the correspondence
claim. Use the existing physical relation for durable advancement and
retain the historical one in full. Add only independent assertions and
paired witnesses after review. No change to query, action availability,
initial values, step, safe, writer precedence or old expectations. Changing
both successors to follow W would erase reachable historical states.
Changing W to H transfers consent. Neither is admissible.

In replay_darwin.odin:53–122 `walk` reads the preimage, runs both queries,
then calls the real writer with the saved guard for arg 1. Its explicit
failure after image and event checks precedes `compare_step`. Keep that
strict replay and its negative test executable unchanged. A new comparison
of abstract policy evolution alone would require separate explicit scope
approval and an independent native observation of every claimed field.
It could never discharge the original same-history store gate. Do not
switch modes on divergence, refresh a guard, insert a compensating Run,
write synthetic rows, splice stores, accept a prefix, or skip suffixes.
Identical durable correspondence for all init rows remains mandatory and
blocked pending owner adjudication. Keep that failed obligation visible
even if every diagnostic reproduces and every physical replay succeeds.

### Typed cross-check at each Run

Use the existing fields in overlap.qnt:4–11,62–116,232–245 and
wire_darwin.odin:31–86. Bind the start from the external inventory before
trusting State.locked_writer (replay_darwin.odin:33–40 takes it from row
zero). Compare last.before against the actual locked Projection. Decode
last.op as Op.Run, target and arg as u64, arg exactly 0 or 1. Require
frozen (u64) and frozenAdmission (Frozen_Admission) to match the saved
capture, including row, selected, selectedRev and nextId (u64), sessions
in order (length equals count, zero-pad to [3]u64) and count (int).
Use the base projection with nextId zero before capture.

| Observation | Independent native source and required comparison |
| --- | --- |
| P, authoritative live policy | From the reread Context and full folded Cohort, call decide_overlap with Run, expected current row, Concurrent_Run (instanceexecution/overlap.odin:14–49 and replay/overlap/run_darwin.odin:28–37). Compare verdict(P) to last.policy (Quint str → Run_Observation.policy of type Verdict). For Reserve require exactly x.Decision{effect=.Reserve, record={session=current.next, revision=current.row, selected=current.selection.digests, phase=.Starting}}. Check both digests against source independently. |
| H, historical query | Check last.reason (str → x.Reason), last.effect (str → x.Effect) and last.first (bool, false) against H. Require H=P as full decisions except when P reserves a session different from target, then H is exactly x.Decision{reason=.Stale}. Check against query on target independently. last.physical (str → app.Desktop_State) is None here, reserved for slot probes. |
| W, locked writer | Submit the original host.Desktop_Run on arg 1 and the live admission on arg 0. Observe run_desktop ownership, failure, record and actual callbacks (run_darwin.odin:96–215). Compare verdict(W) to last.writer (str → Run_Observation.writer of type Verdict). Check last.fit, last.prepare, last.reserved and last.create as four bools against the mode-specific observations below. Never derive actual W from P, H or expected equality. |

Independently predict W for this valid fixture by comparing the pinned
key and guard under the writer lock (instancehost/desktop_darwin.odin:9–46,
instancehost/run_darwin.odin:220–225). Require concurrent true, matching
root, birth, row, selection.present, selection.revision and both selection
digests, next, ordered sessions and count, with a consistent cohort and
live authorization. For an invalidated frozen tuple require unowned
"Stale", zero record and exactly x.Decision{reason=.Stale}. Otherwise
require W=P, including the complete fit decision and committed record
on owned success, or the exact mapped refusal on failure. Check zero
unused fields including Decision.selection and first (instanceexecution/
decision.odin:33–48,106–117). Digests.revision and .instance are each
[32]u8. Session and revision are u64. A projected selected ID alone
cannot establish equality.

At 109/12 require H=P=Reserve with B's record, W=Stale, zero calls
through Create, unchanged B at next 1 and frozen A. Check the abstract
append separately. The new fresh B control must yield the identical P
record through fit, prepare, reserved and reread (overlap_darwin_test.odin:
331–390). At full capacity require H=P=Busy and W=Stale for the stale
guard. After one winner with spare capacity require H=Stale, P=Reserve
and W=Stale. Neither refusal advances either history in those last two
cases. Reject swapped policy/writer and independent mutations of either
verdict, the requested serial, the record or any callback.

## Regression and history accounting

1. Preserve the complete original 109, failing 0–12 and close passing
   predecessor 0–11, including the last equal Reload. Require actual
   reproduction with the frozen consumer and current strict consumer,
   first field, values and exits. Derive the minimum from edges 3,7,12
   after init. `freezeTwo(1,0), Reload(2,0), Run(1,1)` fails at edge 3
   under init. Its two-edge predecessor is unchanged empty B with A frozen.
   Each edge is necessary to capture, change, then exercise authority.
   No shorter word can do all three. Confirm by reduction and replay,
   including all single deletions with disabled inputs distinguished from
   passing words. The same three edges under physicalInit already form
   `frozen_selection_writer_run`. Preserve the existing four-state native
   positive/negative pair at overlap_darwin_test.odin:298–328.
2. Use the disjoint inventories below for the explicit historical minimum
   and paired exact 12-edge prefix witnesses, keeping both equal reloads.
   Add controls replacing B by A
   (equal, frozen A wins), repeating B before refusal, freezing after B,
   and a **new** arg 0 B request after refusal. Check exact B Starting
   record and next 2 only on that new success in the refusal history.
   Mutate each guard component separately, including each digest, next,
   ordered sessions and count, with valid independent fixtures. Preserve
   empty and occupied cohorts and evidence of unchanged peers.
3. Keep the entire old word through 60 and every seeded and directed
   execution. Replay the full historical model word unchanged. Generate
   a separate physical execution from the same action choices. At 13 old
   H is Stale while physical H is Reserve and W still Stale. At 14 old
   Reload A is Busy while physical selects A. At 15 frozen A can then win
   physically. Recompute each later preimage and output independently.
   Distinguish action choice from derived target for fresh Run. Require
   exact input comparison, log every delta or disabled edge, and keep
   any unmatchable exact word open. Never relabel regenerated output as
   the original. Pair all old and proposed executions by start, word,
   trace digest, step and differing field, including successful histories.
4. Preserve tests/deskproof/regressions/overlap/ and its receipt for
   sim/101 step 15, last.reason Busy versus Stale, 61/16/15 states,
   exits 1/1/0. Keep recorded101 in both modes and freeze, three fresh
   reserves, frozen Run with H=P=Busy and W=Stale. Archive 109 separately
   with original, prefix, predecessor, minimum and its predecessor,
   frozen source, probe, seed, command, hashes, complete and portable logs
   and actual exits before and after. Keep historical .baseline negatives
   outside positive discovery. Check in only reviewed replayed minimized
   regressions under tests with complete inputs and approved routing.
   A reproduced failure retains its failure status.

### Directed discovery and historical diagnostics

The anchored `_run$` export in deskproof.md:405–419 includes every
matching name regardless of start. Preserve all 11 in overlap.qnt:265–311,
including the eight init words and three physicalInit words. Only
physicalInit pairs and non-divergent controls may be new positives.
Keep the existing physical minimum. For a separately reviewed additive
witness change, fix the following positive delta (rows include init).
F means freeze, A/B mean reload(1/2), R means reserve(true) and N
means reserve(false). All five start at physicalInit.

| Added positive | Edges | Rows |
| --- | --- | ---: |
| physical_109_prefix_run | Exact inputs 1–12 above | 13 |
| equal_a_run | F A R | 4 |
| repeated_b_run | F B B R | 5 |
| captured_b_run | B F R | 4 |
| fresh_b_after_refusal_run | F B R N | 5 |

Require 11 files / 103 rows before additions and 16 / 134 after,
with unchanged names, words and assertions for the 11. Preserve the
earlier seven / 61 separately (deskproof-repair.md:417–442). Each
positive must reach its last state and exit 0. No result-based filtering.

Keep the two init disagreement witnesses as separate archived
`historical_109_min.baseline` and `historical_109_prefix.baseline`
outside directed and random directories. Neither receives a `_run`
name. Derive from the original under init, checking every transition
and expected state, including abstract c. Run these only as strict
negative reproductions alongside the original, per deskproof-repair.md:
38–46. Require full 61, prefix 13 and minimum 4 states supplied, first
failure respectively at 12, 12 and 3, exit 1, exact field
`run.abstract_native_correspondence expected=Reserve actual=Stale`.
Require the 12- and 3-state predecessors to finish with exit 0. Preserve
the separate 101 receipt and current positive 101 pair above. No generic
nonzero exit, earlier mismatch or cleanup failure qualifies.

## Observable and acceptance ledger

Bind initial mode independently by reviewed inventory and verify it at
every row. Keep strict schema, canonical decimal bigint widths, unique
fields and paths, consecutive indices and legal action guards. Dispatch
only op, target and arg. Compare init and every event including repeats.
Check fresh target against locked next, frozen target against saved next.
Rebuild probe inputs independently. Compare last.before and c in full,
including authorized, live, row, selected, selectedRev, nextId, count,
held, ordered length and every id, revision, plan, instance, grant, phase,
retired and label. Compare frozen, frozenAdmission row, selected,
selectedRev, nextId, ordered sessions and count, lockedWriter, fullSeen
and raceSeen from observed history. Check first, physical, reason, effect,
policy, writer and each callback separately. Keep original race tracking
from historical Stale and full tracking from running A/A/B. Corrupt each
observation individually and require specific rejection with clean controls.

Compare full native decisions including selection and record payloads.
Observe actual fit by selected bytes and digest pair, grant via fixture
mapping at reservation, callback order and counts, committed reread,
directory absence then private creation, no engine and checked teardown.
The historical publication cut in run_darwin.odin stops at reserved with
Indeterminate on owned success. Its false physical bits cannot prove zero
native callbacks. Retain the independent native counts there. Physical
success observes the suffix before Start on that same store. Refusal
requires empty record, zero callbacks, unchanged bytes and inode, reopened
projection, grants and peers. Require independent slot Pending at two and
Busy at three. No expected output may drive an observation.

Coordinator only, after independent design review, following
[the base sequence](deskproof.md) and [repair order](deskproof-repair.md)

1. Freeze originals first. Keep old and proposed model executions separate.
   Through `python3 -B scripts/migration/formal.py` check, then Rust simulate
   safe from init and physicalInit separately, 1000 samples and 1000 ITFs
   each, 60 steps, seed 12345. Rust test all `_run$` with seed 12345.
   Audit exact regular nonempty inventories before searches. Keep full_run,
   race_run, cancel_run, precedence_run, invalid_projection_run,
   physical_slots_run, next_boundary_run, frozen_full_writer_run,
   frozen_selection_writer_run, abstract_101_policy_run and
   frozen_101_writer_run. Inventory additions separately.
2. Require ready Veil, exhaustive definedness and raven quint verify safe
   for both starts and separately verify added assertions. Retain the
   under-10,000 state target including observations without truncation.
   Rust-first raven quint refute noFull and noRace from original init,
   20000 × 60 seed 42 then automatic Veil if needed. Require actual A/A/B
   Reserve/Start with B reload and fourth Busy, and frozen winner, stale
   duplicate and blocked Reload. Keep all old mutants and proof gates.
   Preserve ids 1–4, three admissions, fresh guard next ≤3 or count 3,
   both selections, all target arguments, 22 probes and precedence 1–3,
   malformed counts −1/4, Denied → Not_Found → Stale → Invalid, Unselected,
   0 and max(i64)−1/max/max+1, full and Starting reloads, first cancel
   label, repeat Signal, Unavailable, missing session, peer isolation,
   completion race, equal and conflicting settlements.
3. Preserve Execution.lean reachable_holds_one, terminal_is_final,
   cancel_keeps_others and exhausted_is_identity and default replay.
   No exact algorithm changes. Any such change requires theorem and proof
   first. Complete formal gates before dependent native edits. Only a
   separately approved contract editor may amend overlap.qnt. Later
   adapter scope is tests/deskproof/replay/overlap/ only. No production,
   routing, tooling or other lane changes authorized.
4. Require scoped Odin check/vet, changed tests and importer tests as
   applicable, safety and independent review. Follow the repair order
   of failing prefix, controls, directed, then seeded histories. Require
   every original directed and random replay and every addition against
   the current strict consumer. Keep old and proposed inventories separate.

   * **Positive durable replay** requires the entire positive directed
     inventory above plus all 1000 physicalInit random files, 60 edges
     each, seed 12345, 61,000 rows including initialization, exit 0 and
     exact comparisons throughout. The supplied deskrun8.log:2–6 reports
     these earlier counts and an init failure, without complete evidence.
   * **Historical replay** retains the original unfiltered init invocation
     and all 1000 init random inputs at the same depth and seed, 61,000
     required rows. Record its real exit and first failure. Independently
     inventory each word by frozen inputs and model preimages before
     replay. Require full exit 0 on each word without successor divergence,
     including Busy/Stale cases. For every word with H=Reserve and W=Stale
     require the exact strict failure above at its first such Run, exit 1,
     including original sim/109 at 12. Preserve each failure as a failure.
   * **Diagnostic accounting** uses isolated full-file invocations so a
     batch stop cannot hide later files. Account for all 1000 by digest
     and index, including repeats. Report completed rows, failed edge and
     unexecuted suffix separately. replay_darwin.odin:103–111,124–125,
     151–175 checks image and event before failing ahead of compare_step.
     At 109 this leaves 12 complete rows, row 12 without durable successor
     comparison and 48 later rows outstanding. Check the entire historical
     model word and the independent physical comparison in regression
     item 3. Neither supplies missing native coverage. Stop acceptance on
     divergence. Keep diagnostics separate from positive totals and the
     init same-history durable gate open pending owner adjudication.

   No substitution across versions. Full project test once at final
   integration. Keep all other release and integration gates open.
5. Record actual commit, imports, tools, pin, options, engine, bounds,
   state counts, traces, row totals, terminal exits and complete log paths.
   Key current replay separately by consumer, dependencies, fixtures,
   build and trace hashes. Reuse intact identical passes only. Two heavy
   jobs globally, long last, 180 seconds per search. Timeout is no verdict,
   no identical retry. One isolated system-kill retry. Missing engine keeps
   the gate open. Java only after documented native no verdict for one
   model with immediate teardown. No verification was run for this design.
