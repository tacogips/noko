# Four native replay owners at 71293b6c3

## Decision and evidence

Keep all four unresolved until their real Darwin consumers pass independent
review. No configuration change in this slice. Raven E is pinned at
`9c689bf12b316b184138447ec91661d797d20ef4`. The configured listing in
`.riela/incoming/inventory.log` reports 1154 parts, 19 explicit skips,
8 library notices and 4 unresolved. Five notices lack owners. This is
discovery evidence only. Keep the separate unconfigured negative fixture.

In incoming/raven-src/formal/replay.odin, register_replay needs a non-test
main importing Quint or explicit machine models. checked_traces retains
even a registered program with unresolved models, prefers longest trace
mapping then enclosing program then unique model owner. Generated replay
is per machine, saved replay a sorted path batch. Neither supplies selectors,
independent lengths, paired processes or expected failures. Desk main lacks
the import. Task already has a build and saved replay despite its finding.
Skipping main can leave an importer notice even from a test. Never force
a model, invent an inputs list, or register a path-only success wrapper.

Use [proof dispatch](proof-dispatch-integration.md), each base and repair
contract and [E integration](raven-main-integration.md) cumulatively.
Prefer current source rosters over earlier estimates, retaining each older
generation and every disagreement separately. No route partition before T.

## Parallel work before registration

Land independent literal inventories and refusal tests now while obtaining archives and scoped formal reviews.
Recheck detached work on E. Each `tests/<owner>/check.py` owns its plan (image under replay).
Reuse tests/proof_dispatch.py, native_tests.py and formal_origin.py as in Inbox.
Proposed local Python adapters use absolute paths, check_modes and frozen Dispatch values.

```python
Mode = Literal["none", "speed"]
Selection = tuple[Use, ...]  # producer, ordered names, optional lane root
def commands(binary: Path, lane: Path, producer: str,
             cases: tuple[Case, ...], mode: Mode) -> tuple[Command, ...]: ...  # Desk saved
def corpus(binary: Path, model: Literal["History", "Authority"],
           directed: Path, random: Path, selection: Selection, mode: Mode) -> Command: ...
def interrupt_emit(emitter: Path, directory: Path, selection: Selection, mode: Mode) -> Command: ...
def interrupt_replay(binary: Path, directory: Path, selection: Selection, mode: Mode) -> Command: ...
def witness(binary: Path, kind: Literal["delivery", "delivery_take", "refill"],
            path: Path, use: Use, scratch: Path, python: Path, mode: Mode) -> Command: ...
def stage(revision: str, archive: Path, run: Path, review: Input,
          mutations_root: Path) -> Path: ...  # image aggregate
```

Validate exact Producer, Command and Mutation tuples including argv, inputs, outputs, env, limits and verdicts.
Invalidate completion on entry. Bind held snapshots, origins, before/after hashes, dependency and link closure.
For split streams or silent success use an owner-local foreground adapter with separate raw logs and an
exclusive receipt as Command output. Reopen it and verify child identity, exit, bytes, path digest and mode.
Never infer empty stderr from merged output. Require finish once and revalidate including auxiliary journals.
Borrow rows only within the invocation arena. Join, reap, release once and require clean teardown before publication.

### Desk · tests/deskproof/replay/handoff/testdata

* Bring in the saved-only preflight reviewed at 60ba8aff1 (deskproof.diff),
  including its nine tests. Seal Python helpers too. Run pinned enqueue,
  full and serial-ceiling individually via `BIN handoff PATH` (5/7/2 rows).
  First two exit 0 with exactly one trace passed. Last exits 1, empty stdout,
  step 1 offer.publish.requested_serial expected 72057594037927935 actual 1,
  then exact failed trace 0 path. Reject usage 2, generic failure and success.
  Require separate native enqueue/capacity, changed projection and serial,
  malformed final index and positive legal physical ceiling controls.
  The review covers none mode only. No standalone saved gate.
* Freeze [transport](deskproof-transport.md) dummy peers, framing and
  failed IO first. Keep private/check.py 2/33/31/27 and original 18/26,
  Instances before jobs before handoff, deliverylocal before custody,
  serialized approval/custody, pinned command_witness.py and cut helper.
  Run all six package suites and `BIN MODEL PATH...` per bounded lane with
  same-history private observations, actual effects and verified cleanup.
  Retain handoff safe refutations skipPrepared, skipConfirmed, replaceRoute and replaceLevel.
  Preserve all companion, process, clock, sync, failure-cut and Execution
  proofs and mutants. Close missing native observations in their own lanes.
* Keep transport's 209/2538 baseline. Owner 52, handoff 69, approval 39,
  custody 25, install 13 and overlap **16** positives give 214/2569 now.
  Overlap's 18 declarations include two non-_run historical controls.
  Preserve 11/103 then 16/134 and both separately. Keep 12000/732000
  random across init for all, physicalInit except install and handoff
  physicalSerialInit. Independent ticket directed only. Preserve all
  [handoff](deskproof-handoff-current.md) schema/start barriers, 34 safe
  clauses, tagStable, pairStable, callbackClass, 12 exhaustive checks,
  7+8 violations, six prefix checks and both frozen physical failures.
* **Adjudicate overlap early.** [Recorded results](deskproof-overlap-results.md)
  show 56 init disagreements and 2931 unexecuted suffix rows. Keep
  runSuccessor, frozenCapture, equalReload, both starts, all 1000 unfiltered
  and individual histories per start, 101 and 109. Require strict 109
  full/prefix/minimum exit 1 at 12/12/3 Reserve versus Stale and passing
  predecessors. No physical substitution. Historical durable parity stays
  open pending successor review. Keep all five archived regression triples
  with original and prefix failure and successful preimage.

### Task · tests/taskproof/replay

* Existing mandatory verify:task-command-parity runs tests/task_command/check.py
  without Taskproof. Add one required foreground tests/taskproof/check.py
  call last outside mode loops before reporting success. Propagate failure
  without applying a single-command timeout to the suite. Preserve every
  command/run, custody, process, catalog and enforcement check.
* [Join](taskproof-join.md) plus incoming 86a940fb1 is an interface review.
  After scoped clearance, 2a owns main, strict schemas, retained bytes and
  guardtrace. Replace stale 34/25 tables with additive Interrupt 55 and
  Authority 33, retain History 33. Preflight both closed directories before
  fixtures, directed {test}-{seq} and 1000 run-{seq} × 61 per model.
  Require `BIN traces MODEL DIRECTED RANDOM`, `BIN one MODEL FILE`, pinned
  two-row scalar_rounds_maximum through History and its native test, and
  `BIN vectors FILE` from Accounting.lean and vectors.py exact CASE_IDS.
* Freeze guardtrace begin_emit/publish/end_emit and consume/end_join before
  parallel workhost test, interrupt, authority and accounting adapters.
  For every Interrupt one/traces including mutants create fresh exclusive
  TASKPROOF_JOIN_DIR and request.json binding both same-tree builds, mode,
  selection and argv. Run TASKPROOF_EMITTER with only
  `-tests:workhost.taskproof_emit_interrupt` then validate ordered host.jsonl
  and complete.json before replay wins exclusive consumed. Reject unpaired
  corpus calls. Compare independent writer and host from init per join v1.
  Only dispatch bits cross. Unknown or retried call counts cannot establish
  equality. Preserve prior differences, late latch rules and Open exit 3
  as failure. Run all package tests, expired-slot and full workhost.
* Recover Authority 113, idle_run-2 and both Interrupt 0/1 histories.
  Preserve controls.py, changed digit 1, missing ID 2, both judgment orders,
  collapse, reversal and all exact mutant effects. Resolve extra context
  versus single-line stderr in Stage 3 review. Require late_run-8 row 5,
  idle_fail_true_run-13 row 6 and lost_ack_run-19 row 8 as specified.
  Late execution and real resend remain blockers. Never trim diagnostics.
  Require clean 0, isolated mutant 1 at the predicted field and restored 0.

### Watch · tests/watchproof/replay

* Keep prefix.qnt typecheck and both import closures, Refill.lean,
  attempt_watch budget, TypeScript 3 + 80×24, progress and Miko checks.
  Preserve Delivery 104+80 and Refill 57+80. Run silent exit-0
  `BIN DELIVERY_PATH...` on Delivery only. Require public comparisons
  throughout mixed histories. Build runhost with NOKO_WATCHPROOF_REPLAY,
  canonical NOKO_WATCHPROOF_SCRATCH and resolved NOKO_WATCHPROOF_PYTHON.
  Select one path per process via NOKO_WATCHPROOF_{DELIVERY,REFILL}_ITF
  and runhost.watchproof_{delivery,refill}_witness respectively. Implement
  missing full Delivery from init. Keep existing delivery_take_witness
  with NOKO_WATCHPROOF_DELIVERY_TAKE_ITF separately on take paths. Require original 17
  and four added static tests, both maximum drains 8/254, deadline barriers,
  cuts.py --cli --driver --scratch and all eight mutations.py consumers
  with exact first differences. Recover complete wprun3/watchpub1 archives.
* After repair steps 1–3 clearance, incoming c8a62ae1a permits a separate
  test design. Run runhost.watchproof_delivery_take_boundary in both lock
  orders at 4005/4006/4007 plus delayed poll, seven records through selected
  readback. Before due expect one take and Unknown/Latched, otherwise zero
  and Failed/Applied. Equal/after dequeue-first failures are predictions.
  If reproduced retain first disagreement and require separate production
  review. Independently observe admission, physical write and delivery.

### Ordinary image · tests/desktop_image/replay

* Inventory, custody, probes, formal_plan and replay-only diagnostic already
  exist. Keep accepted=false. Integrate detached ordered plan 4835d59db
  and dependencies. Its 94 synthetic tests per mode grant no launch.
  First exercise whole fake modes through finish including preflight,
  binary replacement, closure drift and missing probes. Validate closed v1
  index and six pinned records before planning. Implement stage and aggregate
  under custody, independently capture actual linker/SDK/inputs and review
  metadata samples. Require authenticated archive and renewed E records.
* Use [full invocation and controls](desktop-image-replay-integration.md)
  with --revision --archive --run --review --review-sha256 --mutations-root.
  Compare held and current generations and alias evidence before each mode.
  Require `BIN ROWS TRACE` per vector position, 107/3620 directed and
  1000/81000 random twice per mode. Reject derived lengths. Require native
  tests, six bad guards, 21 split probes (1 clean, 14 invalid exit 2,
  6 divergent exit 1), requested row 2 mutation 0/1/0, 13-site lowering
  audit and six safe violations outerFirst, skipAppTicket, reuseAppAcceptance,
  hashBeforeStaple, acceptForeignManifest, publishAfterFailure. Keep Approval
  and Work separate and unchanged. Neither tests/desktop_image/check.py
  nor managed replay owns specs/desktopimage.qnt.

## Registration and acceptance

Coordinator retains all individual formal.py operations, exact [refutation
matrix](proof-dispatch-integration.md#producer-and-replay-pairing) and additions,
old/new comparisons, Lean proofs, Rust directed and safe exports seed 12345,
1000×60 except Watch 80×24 and ordinary image 1000×80, ready Veil,
definedness and exhaustive checks per start, Rust-first violations 20000×60
seed 42 with actual witnesses. Keep native replay separate. No new machine
or exact algorithm here. Review and check a changed transition in Quint
before Odin, or prove a new exact algorithm in Lean first.

Only after reviewed real owner execution, integrate in Desk, Task, Watch,
ordinary image order after Inbox. Add mandatory test dependencies with
prepared builds and existing shell, retaining Task's edge. Mirror exact
gate-prefixed reasons in raven.json and DIRECT_ROUTES for these leaves only.
Use LIBRARY_ROUTES with unchanged automatic reason for notices only.

| Gate | Leaves relative to owner above | Library notices |
|---|---|---|
| verify:deskproof | {enqueue,full,serial-ceiling}.itf.json | none |
| verify:task-command-parity | main.odin, history/scalar_rounds_maximum.itf.json | replay parent itself and authority, history, interrupt |
| verify:watchproof | main.odin | tests/watchproof/witness, odin/runhost |
| verify:desktop-image-replay | main.odin | tests/desktop_image/replay |

On unchanged sources predict 1152 parts (remove only Task build and saved replay),
26 explicit skips and 10 notices. Recompute per predecessor, including new importers
such as guardtrace if it imports Quint. Require its own test and reviewed notice.
Keep all formal sources, dot discovery, existing direct scope and single group test.
Preserve the 15 direct obligations in proof dispatch, separate prefix and image producers.
Require recipe equality before any later disjoint execution credit. Watch needs 80 samples,
80 traces, depth 24 and seed 12345. Image's listed depth 60 cannot stand for 80.
Resolve variant and historical-run selection explicitly or keep both obligations open.

Before root edits require private pinned CLI fixtures in native_raven/bootstrap.py and
independent literal expectations in scripts/migration/test_formal_routes.py plus origin tests.
Compare exact scoped and dot labels, predictions, reasons, notices, source/importer rosters,
task bodies and edges. Remove each leaf, importer, package, helper, selected test and call.
Swap owners, models, traces and equal-count variants. Reject ancestor skips, changed reasons,
unexpected build/replay, duplicate or absent notices, lost proofs and hidden runtime inputs.
Require real assertion failure through each caller even with warm receipts, no publication
on stale origins, bad pins, missing logs or interrupted children. Keep partial bootstrap and
validate_plan red until complete. Require zero unresolved, unowned, failed or blocked at closure.
Coordinator alone records checked commit, full log paths and numeric exits, both dependency
paths, cold/warm/fresh and release modes, two heavy slots and 180-second search policy.
Retain scoped vet, package/importer, safety, sanitizer, native bootstrap/path/dependency,
mode and migration checks and one full final test. No checks or activation claimed here.
