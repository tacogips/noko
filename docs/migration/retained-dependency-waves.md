# Accepted dependencies in local dynamic waves

Design for independent review on d3d27e5a873506388fee37f45a2c9943a89260d1. No prior design or review files were present. G18 in parity-plans.md lines 317–330 and README.md lines 283–288 define the missing operation. At a5e62e1, crates/core/noko-runner/tests/integration/fanout_deps_reopen.rs lines 112–125 and 417–485 establish the pointer names, statuses, failed list and join counts. The runner's src/runner/fanout/dependencies.rs lines 50–93 bounds decoded names. We deliberately require local accepted parents even when input claims work was completed elsewhere.

## Parent discriminator

In a private scratch mirror with odin/flowplan and its original relative imports and examples, change only the first declaration at dynamic_test.odin:26 to the following. Keep the success assertion on line 28 and the rest of the test intact.

```json
{"itemsFrom":"/files","dependencies":{"branchIdFrom":"/id","dependsOnFrom":"/deps"}}
```

From the mirror, using the inherited mise toolchain, private HOME and the checkout's Raven output directory, the focused probe is

```sh
odin test odin/flowplan -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=items_from_is_a_plan_two_member -out:"$raven/parent-wave"
```

The first mirror lacked examples/workflows/fanout.json and failed compilation, exit 1, complete log `.raven/completion/retained-dependency-waves-parent.log`. With the fixture linked, one test ran and failed, expected None, got Unsupported, exit 1, complete log `.raven/completion/retained-dependency-waves-schema.log`. These are probe results only. The first rejection prevents every downstream scenario below on the parent. Those are code findings and proposed discriminators, not observed runtime failures. Add the positive case alongside the original in the candidate. Require it to pass and the executable scenario to reach its final sink.

## Contract and changes by failure

All four gaps are product omissions for the opted-in form. The old checks describe the existing form correctly. Preserve them, including their refusal cases.

### 1. Declaration disappears before admission

odin/flowplan/dynamic.odin:48–73 lists three allowed keys and lowers only the items pointer, concurrency and ownership. schema.odin:60–78 correctly rejects everything else. graph.odin:70–74, dynamic.odin:14–25 and local/view.odin:148–156 have nowhere to retain the selectors. Extend only the existing noko-plan-2 itemsFrom path. Add a closed dependencies object requiring exactly branchIdFrom and dependsOnFrom, both text checked by valid_items_pointer, relative to each item. Accept sibling failurePolicy only with dependencies, one of fail-fast (default), collect-all or collect-partial. Reject null, malformed escapes, unknown or duplicate keys, completed-ID lists, mixed static/window forms and all older or unknown formats. Empty pointer is root, distinct from absence. Keep all source, question, writer, command grant and capability checks.

Store a presence bit, two pool spans and a closed policy on Graph_Edge. Project through items_source into checked local put calls and immutable flowcore/plan.odin step spans. Use named initializers, check pool room, keep ownership with the view. Keep the existing source bytes and binding digest path. Check pointer or policy drift against the pinned plan on reopen. No new plan version, permission, provider, workspace inspection, command route or permissive fallback. planhost/planhost.odin:19–28 already enables dynamic admission for the durable profile. Leave other profiles and the static flowrun runner alone.

Add flowplan/dynamic_test.odin and flowplan/local/dynamic_test.odin cases for the discriminator, all policies, rejected shapes, mutated caller buffer, denial, allocation rollback and unchanged legacy bytes. Assert both pointers and defaults after projection. No diagnostic echoes item data.

### 2. Linear issue can launch an invalid or blocked item

flowcore/dynamic.odin:61–83 only finds item spans. runstate/dynamic.odin:42–49 and 104–119 decode them without a graph. flowcore/dynamic_sched.odin:26–52 issues next and joins on a count. For input [d,b,c,a] with d depending on b and b on a, that rule would start d and b first.

Add a pure flowcore/dependency_wave.odin builder invoked by dynamic_check on the exact source bytes before in-place decoding. Use the existing scan, raw spans and pointer_find semantics including last matching object member and strict array indices. Require a JSON string ID and an array of string parents, even for roots. Decode before comparing, with exact byte equality, nonempty and at most 128 UTF-8 bytes, no NUL. No coercion, normalization, path use or interpolation. Collect unique IDs first, then resolve every parent, rejecting unknown, self, repeated and excess parents. Use fixed rows of four u64 words for the original indices below 254, checked before indexing or shifting. Keep bounded name bytes and lengths in value storage. A separate scratch removal pass repeatedly removes roots and their outgoing edges. Reject if any remain, including disconnected cycles. Retain the original rows. Never reorder source spans. Use fixed refusal strings through flowcore/dynamic.odin and the existing runhost/dynamic_host_darwin.odin:14–22 restatement path. Failure on the last item issues zero workers.

Add a dependency variant to the scheduler state in flowcore/machine.odin and dynamic_sched.odin, selected only from the validated source. Keep linear code and its controls intact. At open require used <= limit and n + 1 <= limit - used, including the empty join. On shortage record Step_Limit before worker issue. Every reserve chooses the smallest original pending index with all parent bits accepted, while live < c <= 2. No readiness means wait only if live work can progress. Issue a unique serial, mark live and charge once. Preserve the source serial as wave ID. A free slot refills immediately. Never infer acceptance from next, done, a blob, exit, or a globally matching name.

Use runstate/transition.odin:201–213, 228–245 and 280–291 to check current identity, revision, live key, attempt, phase and parent closure on reserve, dispatch and settlement. Resolve each accepted bit to its unique successful receipt and indexed result in this source wave. Parent closure must precede child reservation. A prior owner's committed success survives validated replay. Its uncommitted replies have no authority. Keep runhost/coordinator.odin:348–375 and 768–810 envelope, slot generation, owner, spent right and join checks. Only publish scratch after definite matching append. Replay the same source and every transition, checking recorded routes, issued keys, closures, payload hashes and order. Refuse forged orphan or duplicate successes even with plausible counts.

Exercise forward references, diamonds, disconnected cycles, escaped duplicate names, missing and wrong types, 128/129 bytes, 0/1/254/255 items, exact and one-short budgets, both capacities and a raw successful exit rejected by the reducer. Check zero worker reservations and zero effects for every invalid graph.

### 3. One failure currently destroys the whole wave

runstate/transition.odin:40–64 and 95–117 call freeze and clear dyn. runstate/dynamic.odin:60–70 requires every result slot. Add dependency-specific settlement before the generic failure path. A definite worker failure closes its exact ticket and retains its evidence. Infrastructure errors, stop, deadline, ambiguous loss and join-size refusal remain global stops. Compute final failure only after the retry decision below. Mark descendants skipped to a fixed point. blockedBy lists direct failed or skipped parents in original index order, recomputed as more parents fail. Never manufacture dispatches or successful receipts for skipped items.

Keep a bounded outcome projection in runstate/journal.odin and dynamic.odin keyed by source ticket, reconstructed from pinned source and receipt history. Retain it through freeze and join, separate from reusable result storage. Expose an ordered read view with index, branchId, status, blockedBy and failedBranches (failed and skipped IDs). Historical failed attempts stay in receipts even after a successful retry. Recompute the projection on replay, with no second journal or changes to header 5, record tags or legacy encodings (runstore/codec.odin:59,124 and image.odin:120–158). Test via runstore round trips with actual payload reads, old stores and legacy rejection of unknown formats.

* Fail-fast stops new issue on final failure, skips descendants and cancels other unfinished branches. Keep accepted siblings. Use existing stop and pool drain. Distinguish logically cancelled work from an uncertain physical dispatch. Retain its uncertain key and custody until stop is confirmed. No join.
* Collect-all drains independent ready and live work, then fails with no join if any branch failed or was skipped.
* Collect-partial drains the same work and permits one join, even with no successes. For losses use a bounded JSON object with branches containing accepted index, branchId and escaped result text, and failedBranches containing index, branchId, status and blockedBy. Order both lists by original index. Preflight escaped sizes and fail closed on overflow. Never feed a shortened array into a positional batch gather. Reject collect-partial with a positional data Gather join at plan validation unless its full receipt contract can be met. Use a pass join for partial reports.
* Without losses every policy uses the existing ordered JSON string array, including [] for empty. Only accepted outputs enter the arena. Preserve the data gather's stored source and digest checks in runhost/data_host_darwin.odin:85–109. A join is readied once, with no live worker, no retry and no unresolved item. Decide closure on the last settlement, since coordinator.odin:903–918 treats idle without active work as internal failure.

Test [a,b,c] at capacity one, a failing and b depending on a. Assert failed/skipped/cancelled and one launch by default, failed/skipped/completed and two launches under either collect policy, blockedBy [a], failed IDs [a,b], join counts 0/0/1. Repeat with c live under fail-fast and with multi-level skips. Compare the reopened projection and exact join bytes.

### 4. Recovery cannot retry a closed failure

runstate/transition.odin:237–254,292–305 rejects frozen work and rotates attempts on open tickets. command_step.odin:11–20 addresses lost dispatches. Neither authorizes retry of a closed failure. Never thaw a terminal or reuse Replace_Reserve or prompt operations.

Proposed explicit opt-in for review is a boolean retryFailed on the dependency declaration's fanoutDecl, default false, allowed only for a declared repeatable local command with the existing execution grant. Include it in the same checked lowering and identity tests as policy. It requests at most one retry per failed index. Repeatability alone, takeover and collect policy alone never request it. No grant may be inferred from this bit. Require a joined, verified, definitely ended command failure with the matching committed report (command_host_darwin.odin:215–239 and commandrun/command.odin:143–165). Restrict to a genuine nonzero normal exit, validated from canonical host metadata, never a stdout substring or caller claim. Revalidate the recorded failure payload on replay. Missing proof, uncertain stop, loss, cancellation, policy denial or stale owner cannot issue a retry.

At that failure commit, preserve the failed receipt, remove live membership and mark retry pending only if the remaining unissued items, outstanding retries, this extra issue and join all fit and attempt/revision bounds hold. Otherwise apply final failure policy. Descendants wait while retry is pending. Use ordinary Reserve after commit or reopen with the same index and wave, fresh serial and higher attempt, then ordinary granted Dispatch. Recheck stop priority and ownership. A failed retry is final. For an orphan dispatched dependency worker disable ordinary can_repeat takeover, retain the uncertain key via existing ambiguous handling and forbid replacement. Recovery may rotate unlaunched reservations. No unconfirmed stop is a retry permit. Do not release worker inputs, handles or slots until joined.

In tests/dynamic_fanout/check.py add dependency_wave_reopen to the existing process path using the offline command fixture and driver barriers. Source order [d,b,c,a], capacity two, shared-workspace declaration where required, collect-all and explicit retry. Issue c then a, accept a then c with b held until both are accepted. Fail b once, stop the process just after its failure receipt commit and before Reserve. Reopen from disk under a new owner. Expect source 1, c 2, a 3, b 4 failed, b 5 accepted, d 6, join 7. Check one effect each for a,c,d, two for b, no source repeat and one ordered gather [d,b,c,a] of the actual results. Compare uninterrupted execution. Race old success against retry and inject duplicate and orphan successes through production transitions. Verify unchanged head on rejection. Cut before and after source commit, reservation, dispatch, result sync, acceptance and join commit. An open unconfirmed dispatch must retain custody and never relaunch. Verify no residual child or worker. Include denial, missing report, one-short retry budget and second failure. Use synchronization events, no timing assumptions.

## Proof, replay and implementation boundaries

Extend odin/flowrun/proofs/DynamicWave.lean beside opened, kept, room, joined and progress. Preserve linear theorems. For a finite DAG with strictly increasing topological rank along edges prove by transition induction that pending, live, accepted, failed, skipped and cancelled partition original indices, accepted is parent closed, live has accepted parents, live count respects capacity and accepted results are immutable. Retry moves a closed attempt back to pending without adding an accepted entry. While scheduling, used + pending count (including retries) + 1 <= limit. Issue exchanges one pending for one used, retry admission checks the additional unit, and skips only reduce pending. With no live work after skip propagation a minimum-rank pending node is ready. Prove unique eligible join and that indexed writes commute at distinct indices, hence ordered gather is invariant under accepted completion order. Model stops separately. These theorems do not prove file durability or process termination.

Extend odin/runstate/dynamic_wave.qnt and dynamic_replay/main.odin with independent small graphs, policy, owner, stop evidence, retry, receipts and ordered join observables. Record all action inputs, compare init and every step through actual compiled plans and public prepare/replay, never synthesize actual state from expected fields. Include directed failure cuts and stale replies in seeded coverage. Retain minimized failing inputs under tests/dynamic_fanout and generated ITF, seed and logs under .raven. Add a control to tests/dynamic_fanout/mutations.py removing accepted-parent readiness. Require clean success, the named early-issue mismatch on the mutant, restored source equality and clean rerun. Compilation failure is no kill. Keep M1–M9, all old witnesses and names.py counts. Put additional assertions in the existing selected test bodies or unrestricted runstate tests and executable cases. Do not change shared tasks.

Keep pure state in flowcore and runstate. Use flowrun/core.odin aliases only as needed. No reverse imports or new runtime dependencies. Add focused package-local files under flowcore, runstate and runstore for new helpers and tests, plus runhost/dynamic_test.odin and dependency_wave_darwin.odin only for host-specific checks. Keep graph values pointer-free across workspace copies, bounded by source and issue limits. Avoid large per-ticket graph copies. Check arithmetic before narrowing, allocate owners with checked errors, unwind partial construction, publish once, and fault each allocation. Reuse the joined pool, owned result arena and stable slot storage. Exercise fatal bad memory and vet checks. No vendor change.

## Verification and review

Review the invariant, retry authorization and partial output contract independently before implementation. Keep ODIN_CHECK_RELEASE unset, derive modes from scripts/check_modes.py and use odin check for vetting. Resolve scratch with mise exec -- python -B scripts/odin_paths.py before changing HOME. Use a private run directory and private product HOME, no live providers, real credentials or UI. For a focused candidate discriminator use the following only when needed before sealing.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/retained-dependency-waves-discriminator.json test:flowplan
```

Run all mandatory tasks once together in sealed verification.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/retained-dependency-waves-verify.json \
  test:flowplan test:flowrun test:planhost test:runstate test:runstore test:runhost \
  verify:dynamic-fanout verify:fanout-window verify:durable-window verify:session-diff \
  verify:durable-plan verify:data-steps verify:workflow-calls verify:step-combinations \
  verify:run-reconcile verify:run-identity verify:safety verify:packages
```

Keep distinct stage reports, exact commit, final exit statuses and complete log paths for builds, proof, replay, controls, restoration and checks. Missing evidence remains open. Independent implementation review must cover that same checked commit. Full --all belongs to coordinator integration only.
