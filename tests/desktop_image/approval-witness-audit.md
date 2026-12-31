# Approval Q · audit of the 75 recorded refutations

**Invariant.** For each reviewed control T, start both executions at Q's
init. Through every proper prefix of the recorded input sequence, ordinary
step and T must both produce exactly the logged state and satisfy safe.
On the last input from the same reachable cursor, ordinary step must
produce the specified safe alternative. T must produce exactly the logged
state, differ for the first time by the intended deletion, and falsify
both safe and the particular safe_T. All evaluations must be defined.
A different counterexample leaves T open.

This is a design for supplementary local evidence under the
[approved protocol, lines 1490–1611](../../docs/migration/desktop-image-approval-protocol.md#coordinator-acceptance-and-subsequent-replay)
and [Q](../../specs/desktopimageapproval.qnt). It grants no execution
approval. Only the coordinator may prepare and, after independent review,
execute a local diagnostic. Use a fresh private directory under .raven
for derived files and receipts. Retain originals read-only. No changes to
the tracked module, compiler, formal wrapper, gates, packages or replay.
No new state machine or exact algorithm is proposed. A change requiring
either returns to design for its invariant and model checks or theorem
and proof before implementation.

## What the samples show

Indices count transitions from state 0. The directed twin's
firstDifferingEdge locates its own ordinary comparison row. It neither
counts the simulator's states nor includes the twin's later probes.

| Supplied apneg2 log | Twin edge | Actual last index / states | Extra inputs by actual index | Last audit pc and input (offer, sample) |
|---|---:|---:|---|---|
| skipProduced | 142 | 144 / 145 | 3 and 134 (24,1) | 145 (115,1) |
| skipVerified | 204 | 207 / 208 | 3 and 134 (24,1), 168 (27,1) | 207 (116,1) |
| selfReview | 189 | 192 / 193 | 3 and 134 (24,1), 168 (27,1) | 189 (118,118) |
| skipApproval | 208 | 211 / 212 | three additional transitions by count | 211 (117,1) |

Q includes competingReserve in common and duplicateProposal from pc 2.
Their refusals can leave the cursor unchanged while recording a new edge.
Keep them all. In skipProduced the first 115 at 142 sends the omission,
143 services it and only 144 writes. In skipVerified the first 116 at
206 precedes service at 207. These are observations from text, without
a semantic verdict. The supplied logs are a subset. Summary entries
alone cannot complete it. The supplied appos1 exit 1 with an operation
error and no result gives no ordinary verification verdict.

## Freeze inputs before running anything

Use only coordinator-provided immutable local bytes and separately trusted
digests. Pin the reviewed source revision
`70305988e3c4d45fa1c2d9d22dbab5410f2100b8`, Q SHA-256
`ee03d7c4c1a7827beb266ac384b6be58180f797d04f1ac42ccea50bb317724f3`
(no imports), approval-inventory.json SHA-256
`15e3ba053be346313fea13b8ed58f267656030f2826d62725dad8423763ec5f9`,
Raven commit `9fb5bc05a5e8e5299daec843e15e59b1f72c0258` and executable
SHA-256 `6dfcb23778358a2fa3c8edbe7ee96b3638016df957f896de544fe1acbafffbd9`.
Bind the approved protocol, guards, meaning and runs reviews, source
check, original command receipts, complete logs, directed inventory and
original ordinary twin ITFs with their intact directed receipt. Require
the exact recorded toolchain, including Quint 0.35.0 compiler, Rust
evaluator, resolved executables and dependencies by content, versions,
platform, options and environment affecting evaluation. Verify provenance
against original build/run evidence. A version string, path or newly
computed hash alone cannot establish historical identity.

1. Freeze a bijection from the 75 inventory controls to nullary Q actions
   T = relation(d,d), distinct offeredSite constants d, matching safe_T
   definitions actually conjoined in safe, directed control twins and
   original refutation receipts. Check step = relation(0,0). Review each
   site against the protocol control and first-difference tables. Record
   its required old operands, guard, ordinary and faulty outcomes and
   copy sources independently of the refutation output. No inference of
   T from a filename, last offer or violation text. Retain search history
   including unsuccessful attempts. Ambiguous selection or conflict stops
   admission.
2. Require the exact reviewed argv for each original Rust simulator
   refutation of Q, positional safe, main desktopimageapproval, init init,
   --step T, --sim-samples 20000, --sim-steps 1024, --seed 42. Check
   wrapper, time budget, engine, thread count, completed teardown, exit 0,
   pass receipt, full stream capture and log digest. Require exactly the
   simulator refute header with these bounds and four threads as supplied,
   one state sequence and one terminal `violated safe: simulator, N states, seed 42`
   matching the sole results entry. No other output, errors or truncation.
   Log paths in receipts are provenance only. Never follow input paths,
   execute supplied scripts or evaluate log text.
3. Parse strictly with a closed grammar. Reject duplicate JSON keys,
   wrong types, unknown schema, extra or missing records, noncanonical
   numbers, booleans as integers, escapes in identifiers, trailing data
   and partial reads. For each consecutive [State i] from 0 through
   N−1 require exactly audit, cursor and edge in the pinned Rec format
   with every literal field exactly once. Require 2 ≤ N ≤ 1025 and
   canonical decimal integers fitting signed 64 bits. Check both cursors
   against Q's cursorDomain (pc 1..318, lane 0..39, number 0..9,
   carry 0..699, scope 0..4). At zero require both (1,0,0,0,0) and
   edge (0,0,0,0,0,1) in API order. Thereafter require audit equal to
   the previous cursor, positive offer and sample, sample below 65536,
   representable key, disposition 1..8 and next = pc + 318 × lane of
   the post cursor. Preserve full output and effect including low bits.
   Use the existing strict typed ITF requirements for twins, including
   canonical #bigint, source, status, exact variables, indices, frame,
   digest and inventory length. Never convert a simulator log into ITF.
4. Before launching the supplement, compare the actual last audit and
   complete pair to the pinned twin's audit and pair at its own first
   difference. Require that exact concrete challenge. Compare the two
   sequences through their respective challenge inputs for reporting,
   recording lengths and first discrepancy even for equal lengths.
   Distinguish a nonidentical prefix from a different challenge. Preserve
   every extra step for semantic checking. A changed site, operand, held
   prerequisite or different challenge remains open for review. Never
   realign by deleting events, substitute a twin or pick another seed.

Reject malformed, missing, stale or unverifiable inputs before any child
process. Bound reads by the authenticated sizes and schema limits. Admit
only regular files from the fixed input manifest, with no aliases,
symlinks or traversal. Freeze the exact bytes checked through use.

## Local interface and ownership

The following is a typed value contract for the future diagnostic.
I64 denotes a checked signed integer, Index a nonnegative bounded index,
Digest a SHA-256 value, Name a member of the reviewed inventory and Seq
an immutable ordered sequence. All fields are required.

```text
Cursor = (pc, lane, number, carry, scope: I64)
Edge = (offer, sample, disposition, output, effect, next: I64)
State = (audit: Cursor, cursor: Cursor, edge: Edge)
Input = (offered, sampled: I64)
Control = (step, offeredSite, safeConjunct, twin: Name, deletion: I64,
           twinEdge: Index, reviewedCase: Digest)
Blob = (bytes: Bytes, digest: Digest)
Source = (control: Control, receipt, log, twinITF: Blob)
Witness = (control: Control, states: Seq[State], inputs: Seq[Input],
           twinAlternative: State, source: Digest)
Plan = (module: Blob, selectors: Seq[Name], witnesses: Seq[Witness],
        manifest: Blob)
Finding = (step: Name, index: Index, field, expected, observed: Text)
Result[A] = Open(Seq[Finding]) | Complete(A)
prepare(pins: Blob, sources: Seq[Source]) -> Result[Plan]
assess(plan: Plan, receipt: Blob, outputs: Seq[Blob]) -> Result[Blob]
```

Pins bind the entire reviewed input manifest. Source digests bind all
three blobs and the control. Selectors are the exact derived names
reserved in the manifest. Both operations are pure over borrowed
immutable bytes. The coordinator owns files, child lifetime and closure
of logs. Returned values own their retained contents. No pointers into
temporary parsing storage survive. Complete(plan) permits review only.
Complete(report) records this audit only. Empty or partial results cannot
mean success.

## Deterministic supplement

Use one test-only copy of the exact single module, inserting only fresh
test actions and runs immediately before its closing brace. Removing
the insertion must restore the source byte for byte. Generate two runs
per control, for example qwa001ordinary and qwa001deleted, numbered in
inventory order. Use fixed templates and checked integer literals only.
Resolve symbols from the frozen table. No code or names from log text.
Use blocks of at most 16 consecutive actions joined by then with expect
at each row, and group blocks in order with fan-out at most 16 using
named actions like Q's followStopped. Each run starts once with init.
Blocks continue the preceding state. No reseeding, intermediate init,
state injection, cross-control chain or unbounded expression expansion.

For logged states L[0..m], define u[i] = pick(L[i].edge.offer,
L[i].edge.sample) for i = 1..m. No other logged value drives execution.
Check both initial states against L[0], initial, initialRow and safe.
For each i perform these assertions in the indicated phases.

* **Before** either action, let c be its current cursor. Require c equal
  to L[i−1].cursor and L[i].audit. Require applicable(c) contains
  keyOf(u[i]) and keyInput(keyOf(u[i])) equals u[i]. Check membership
  of prefer(c,0) and prefer(c,d) separately. Never require the recorded
  pair to be preferred. In relation, draw zero can select every such key
  in either execution. The other branch checks membership and uses the
  same applyInput. This proves input reachability without guessing draws.
* **Execute** ordinaryInput(offer,sample) in the ordinary run and
  selectedInput(offer,sample,d) in the deleted run, including every
  prefix event. Both use Q's own membership guard, reduce and publish.
  Preserve the entering audit and simultaneous writes. No second
  implementation of Q. The independent ordinary specification is
  expectedRow(c,u[i]) from Q's audit section, which never uses deletion
  or reduce. The independent prediction of the mutant relative to the
  log is the actual selected action on these inputs, with the final
  branch checked against the pre-reviewed case.
* **After** each action compare audit to c and the entire (cursor,edge)
  to the corresponding (after,event), using audit for the old argument
  in post-state expressions. Require the ordinary result equal to
  expectedRow and safe on every row. Require both complete states equal
  to L[i] and safe for i < m. Require the deleted state equal to L[m]
  at m. Require the ordinary final state equal to the entire independent
  twinAlternative and different from L[m]. Compare all 16 scalars,
  including unchanged values, packed operands, next, exact output and
  effect. This gives reachability by induction and rules out any earlier
  difference, including one that preserved safe.
* **At m** require the reviewed ordinary refusal, fence, withheld right
  or correct delivery and the exact erroneous action. For the ordinary
  guarded-site cases require guardedSite(c,u[m]) = d, no secondSiteFault
  with effectiveWord(c,u[m].offered), and exact agreement with
  siteRejection and admitSite respectively. Verify the affected action
  against the protocol independently of those helpers. For ackAsStart
  guardedSite is zero. Require the base opcode 7 delivery at the reviewed
  pc, wireDeliver, isAckDelivery and actual positive delivery in both.
  Compare dispatchAck against startPermit with the exact copy tags,
  answer effect and deliveryTarget. Inspect the separate deletion branch
  in reduce. For retained rights or erased reservation inspect that
  immediate update. For skipVerified require service with ownerReply
  versus negativeReply, for skipProduced and selfReview the forbidden
  write versus ordinary refusal. Later use never substitutes for the cut.
* Require safe_T on the ordinary alternative and explicitly expect
  not(safe_T) and not(safe) on the actual last deleted state. Evaluate
  the named expression directly even if total or counts already fails.
  Record collateral failures separately where observed. A general safe
  failure alone earns no credit. Never assume only one conjunct can fail.

## Review, execution and retention

Before execution an independent reviewer checks the implementation,
input provenance, all 75 case bindings and exact generated diff. Reconcile
every literal and index to original bytes with a separate read, including
block boundaries, both final expectations and the exact selector set.
Inspect original lowering and binding evidence for draw order, membership,
old versus new reads, deletion dispatch and safe conjuncts. Check for
shadowing, lazy or vacuous assertions, dropped rows and accidental
selection of existing runs. Require rejection examples in review for
swapped receipts, truncated logs, duplicate fields, an omitted refusal,
changed copy bit, wrong deletion, earlier divergence and a different
failed conjunct. Do not launch extra formal jobs for these examples.

After approval only, the coordinator uses the existing formal evidence
wrapper for a single deterministic Rust Quint test of the private copy
with main desktopimageapproval, anchored match
`^qwa[0-9]{3}(ordinary|deleted)$`, seed 12345 and private out-itf
`{test}.itf.json`. No original test matches. No search, random action,
new verification, refutation or repeat of an existing test. Check the
actual compiler resolution and selected bodies against the reviewed
insertion. Require exit zero, complete clean logs, exactly 150 distinct
expected passes, no skipped or failed selection and exactly 150 intact
typed traces. Independently reconcile each trace of m+1 states to the
same comparisons above and to its partner. Treat unsupported forms,
missing observability, timeout, resource failure or incomplete evidence
as open. Return for review without changing bounds or trying another
backend.

Record per T the original argv, receipt and complete log paths and
digests, final status, N, full ordered inputs and states by digest and
path, twin comparison and prefix discrepancies, first differing index,
both full final states, guard, named failure and evidence references.
Record any mismatch with index, field and both values. Distinguish
incomplete checks from demonstrated wrong witnesses. Preserve failures.
Publish an aggregate only for the exact 75 with independent review.

Key this supplement separately by every frozen input and review digest,
source and import closure, ordered controls and raw logs, toolchain and
Raven pin, generator, templates, parser, assessor, generated bytes,
selectors, argv, environment and limits. Retain final exit, complete
stdout and stderr paths, digests, counts, durations, trace manifest and
reviewed report. Reuse only an identical pass with all artifacts intact.
Any discrepancy reopens the affected evidence. No reroll, retagging,
identical timeout retry or automatic rerun. A prose commit cannot rebind
a verdict to another source revision.

All original protocol obligations remain separate, including readiness,
source check, directed assertions and continuations, fixed simulation,
exhaustive ordinary Veil safe and definedness, all original Rust-first
refutations, independent review and current-consumer replay. Preserve
the existing limits, retry rules, safety checks and final integration
suite. This audit supplies no replacement verdict and authorizes no
dependent Odin work.
