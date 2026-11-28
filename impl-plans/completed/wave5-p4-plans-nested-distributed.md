# Wave 5 Child Plan: Phase 4 Plans for Nested/Fanout Runner & Distributed Controller/Worker

**Plan ID**: `wave5-p4-plans-nested-distributed`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-workflow-runner.md` (§2, §8, §9, §11, §12, §13), `design-docs/specs/decisions.md` (D1–D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, idiomatic Rust Phase 4 implementation plan documents covering nested/fanout workflow execution (`noko-runner` + `noko-session`) and distributed controller/worker execution (`noko-distributed`):
1. `impl-plans/active/p4-runner-nested-fanout.md`
2. `impl-plans/active/p4-distributed-controller-worker.md`

These plans capture 100% of upstream `vemna` and `riela` capabilities including Step 3 adversarial review refinements: expected-job completeness in `proves_cancellation_stopped` (`W5-DES-01`) and worker-controlled default-deny `allowed_plugins` authorization (`W5-DES-02`).

### Reference Sources to Imitate / Trace (Read-Only)
- Plan format & template: `impl-plans/templates/plan-template.md`, `impl-plans/README.md` (keep each plan < 600 lines, hard cap < 1,000 lines, no full function bodies).
- `p4-runner-nested-fanout.md` upstream refs: `/Users/taco/gits/tacogips/vemna/design-docs/specs/design-run06a.md`, `vemna/internal/runner/{nested,crossworkflow,dynamic,fanout,loop_*,entry_rerun,gitfinal,operator_cancel}*`, `vemna/impl-plans/active/run06a-*.md`.
- `p4-distributed-controller-worker.md` upstream refs: `/Users/taco/gits/tacogips/vemna/internal/distributed/*`, `vemna/internal/store/schemalock/*`, `vemna/impl-plans/active/p4-core-distributed.md`, `vemna/impl-plans/completed/run04-distributed-*.md`, `/Users/taco/gits/tacogips/riela/Sources/RielaCore/Distributed{JobController,WorkerNodeExecutor}.swift`.

### Explicit Non-Goals & Forbidden Changes
- Do NOT write Rust production code in `src/` or edit `Cargo.toml`, `mise.toml`, `design-docs/`, `formal/`, `impl-plans/README.md`, `AGENTS.md`, or `CLAUDE.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Write in English with zero emojis. Do NOT run git commits, branches, or worktrees.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `impl-plans/active/p4-runner-nested-fanout.md` (Crates: `noko-runner`, `noko-session`)
Must specify subtasks, module paths, trait/struct/enum signatures, invariants, pitfalls, and test matrices covering:
1. **Nested Invocation Journal, Checkpoints & Recovery Fencing** (`nested/`):
   - Deterministic child session ID `nested-v1-<sha256>` over big-endian `u64` length-prefixed UTF-8 strings (`"riela.nested-session.v1"`, `"3"`, `parent_session_id`, `source_execution_id`, `branch_id`).
   - Universal publication hook attachment helper wiring `RoutingReconciler`, `RoutingDecider`, `CarriedPayloadFields` (`loopGuardOutcome`), and `PreCommitHook` across all 6 publication sites (`agent`, `stdio`, `plugin`, `projection`, `input-filter skip`, `staged-route replay`).
   - 8 ordered recovery checkpoints (`Prepared` -> `BeforeChildNodeEffect` -> `AfterChildEffect` -> `AfterChildNodeResult` -> `ChildTerminalPersisted` -> `ParentIntentPersisted` -> `BeforeParentPublication` -> `ParentPublicationPersisted`; `Prepared` strictly AFTER canonical commit).
   - Runnable-parent preservation (`NestedRecoveryInterruption`, `FanoutDispatchPending`, resumable fanout branch `MaxStepsExceeded` skip `mark_session_failed`).
   - Pure total `decide_nested_recovery(kind, child_status, terminal_receipt, parent_message, recovery_reason)` handling recorded `recovery_reason` fence, delivered `parent_message`, terminal receipt replay, resumable fanout branches, running children (settling only when local join-boundary + inner-handoff checks hold, else fencing), and `Created` child launch from immutable reservation snapshot.
2. **Cross-Workflow & Dynamic Workflow Dispatch** (`crossworkflow.rs`, `dynamic.rs`):
   - Cross-workflow max depth `8`; `validate_cross_workflow_targets` on fresh/rerun entry ONLY (never on resume so pinned reservations stay runnable); `_rielaCrossWorkflow` payload attachment.
   - Dynamic workflow: staged replay checks existing `dynamicWorkflowResult { outcome: "invalid" }` receipt BEFORE iteration counting; `prior_deliveries` counted strictly from earlier `ExecutionCompleted` executions; `iteration > max_iterations` -> `BudgetExceeded`; stamps emitting node's `agent_sandbox` and `agent_tool_policy` onto generated agent nodes (no privilege escalation), clamps `node_timeout_ms` and `max_loop_iterations`; `OnFailureReturn` delivers single idempotent invalid receipt with zero child sessions/journal rows; `OnFailureFail` fails parent immediately.
3. **Fanout, Join, Ownership & Local Boundary Settlement** (`fanout/`):
   - `items_from` (JSON array) & `context_from` (pointer `<= 1,024B`, value `<= 8 MiB`); empty wave durable staged checkpoint + single idempotent empty `fanoutJoin` receipt; non-empty wave (`k >= 1`) reserves `0..k-2` idempotently and commits `k-1` atomically with cursor advance via `CommitNestedPublication`, storing wave descriptor in `DispatchMetadata` (recovery never re-evaluates branch expressions).
   - Write ownership (`ReadOnly`, `SharedWorkspace` allowed; `IsolatedWorkspace` rejected; `DisjointPaths` rejects unsafe/absolute/`..`/prefix overlaps) + `ChangeEvidence` reduction.
   - Bounded concurrency (`Semaphore`, `JoinSet`, `CancellationToken`, `max(1, min(selected.len(), directive.concurrency, req.max_concurrency))`) and failure policies (`FailFast` cancels & drains siblings, `CollectAll`, `CollectPartial`).
   - Unified `classify_fanout_branch_state` checking resumable `Suspended`/`Failed(MaxStepsExceeded)` BEFORE generic terminal checks; local join-boundary settlement settling inner nested invocations first, preserving `last_exec.accepted_output`, and constructing `RootOutput` deterministically via `build_nested_child_terminal_snapshot`.
4. **Loop Guard, Rerun/History, Git Finalization & Operator Cancellation**:
   - `effective_convergence_policy` (`Authored | Default(4, 2) | Disabled | Inactive`), terminal corridor redirect (`loop_guard_terminal`, `accept-with-residual-risks`), terminal-step reserve (`max(3, corridor.steps.len())`), entry `max_session_attempts` + post-step token/wall-clock budget checks (emit `budget_exceeded` once).
   - Rerun target validation, forward reachability graph, carried inbox, source-status rule (reject `Created`/`Running` ONLY when evidence/history would be imported), `review_finding::replay_variables`, `_rielaHistoryContract` 4-tuple SHA-256 verification before atomic `import_accepted_history`.
   - Git finalization evidence policy (`codex-design-and-implement-review-loop` / `workflow-output`, `noko/git-commit` & `noko/git-push` with `vemna/`/`riela/` aliases, 40/64 hex `commitHash`, `InvalidOutput` prefixed `git_finalization_evidence_invalid:`).
   - Thread-safe first-writer-wins `OperatorCancellation` formatting `"operator_cancelled by <actor>: <reason>"`.
5. **Lean 4 Traceability**: Cross-reference `formal/NokoSpec/Core/NestedFanout.lean`.

### Deliverable 2: `impl-plans/active/p4-distributed-controller-worker.md` (Crate: `noko-distributed`)
Must specify subtasks, module paths (`crates/noko-distributed/src/...`), trait/struct/enum signatures, invariants, pitfalls, and test matrices covering:
1. **Models, Cross-Process `StoreLock`, Atomic Snapshot, Archive & Artifact Store**:
   - `<file>` canonical sorted-key JSON (`version = 1`, `0600` temp -> `fsync` -> rename), `<file>.lock` re-entrant `flock`, `<file>.history/<digest>` retaining newest 16 eligible terminal jobs inline (excluding unacknowledged cancelled claims), `<file>.artifacts/<sha256>` (`0700` `O_NOFOLLOW`, controller validates export contract, count `<= 16`, size `<= 512 KiB`, path safety, and computed SHA-256 BEFORE materializing any file).
   - Hard capacity limits (`10,000` jobs, `32` active, `16` retained terminal, `512 MiB` snapshot, `1 GiB` archive, `5 MiB` job, `1 MiB` payload, `1,024` workers, worker capacity `1..=1024`) failing closed with `StoreCapacityExceeded`.
2. **Fenced Controller State Machine & Stop-Proof (`controller/`)**:
   - `Queued -> Leased | Cancelled` (unclaimed `Queued -> Cancelled` needs no worker ack), `Leased -> Succeeded | Failed | Cancelled | Lost`; all terminal statuses absorbing (`AcknowledgeStopped` only stamps `stopped_at`).
   - Separated authority gates: `Register` mints fresh `IncarnationId` and marks prior leased jobs `Lost`; live-lease ops (`Renew`, `AppendEvents`, first `Complete`) require current incarnation + active non-expired lease + matching `(worker_id, incarnation, token)`; persisted `Complete` replay returns idempotently on identical `JobResult` or fails with `ConflictingResult` on divergence even post-expiry/archive; `AcknowledgeStopped` accepts expired lease timestamp on `Cancelled` jobs with matching original `(worker_id, incarnation, token)` and current incarnation while rejecting archived jobs (`StaleLease`).
   - Pre-materialization `decide_complete(job, result)` export-contract authorization: successful typed `NodeRequest` must match exact requested `exports` set; failed or untyped jobs must return zero artifacts.
   - Contiguous `AppendEvents` (`<= 16` events, `<= 16 KiB` each, idempotent replay, `ConflictingJob` on divergence, trailing `128` retained, exact `event_count`).
   - **Cancellation Stop-Proof (`proves_cancellation_stopped`, W5-DES-01)**: cycle-safe traversal via `SessionTreeReader` (`nested_child_session_ids`, `load_strict_read_only`), derives `expected_jobs` from non-imported, non-skipped remote executions matching `remote_steps[workflow_id]`, fails closed on unreadable evidence, and returns `true` iff EVERY `expected_jobs` ID exists in `owned_jobs` AND every `owned_jobs` entry satisfies `Succeeded | Failed | (Cancelled && (lease.is_none() || stopped_at.is_some()))` (`Lost`, `Queued`, `Leased`, missing descendant job -> `false`).
3. **Queued Dispatcher & Confined Worker (`dispatch/`, `worker/`)**:
   - `QueuedNodeExecutor`: future deadline (default `300s`), pre-attach export validation, `100ms` poll, `riela-worker` events, cancel-on-error, `20s` unmasked cancellation stop-proof wait (`"remote cancellation has no proven worker stop"`).
   - `WorkerExecutor` & `WorkerLoop`: `PinnedRoot` (`O_NOFOLLOW`) path confinement; **worker-controlled default-deny `allowed_plugins: BTreeSet<PluginId>` (empty default, W5-DES-02)** applied to both built-in and manifest-backed plugins after wire alias normalization (`vemna/`/`riela/` -> `noko/`), requiring configured `PluginResolver`, explicit allowlist membership, and absence from privileged denylist (`noko/git-commit`, `noko/git-push`, `noko/workflow-create-register-run`), failing with `PolicyBlocked` and zero resolver calls on any denial, forbidding job payloads from granting worker permissions, and rejecting outputs with `runtime_finalization_token`; lease renewal at `lease / 3`, event batching `<= 16`, two-process integration test.
4. **Lean 4 Traceability**: Cross-reference `formal/NokoSpec/Core/DistributedLeaseFence.lean`.

---

## Parallel Execution and Edit Safety Protocol
- Read the latest `design-docs/specs/design-workflow-runner.md` before writing.
- Touch ONLY this plan's declared `writePaths`:
  - `impl-plans/active/p4-runner-nested-fanout.md`
  - `impl-plans/active/p4-distributed-controller-worker.md`
  - `impl-plans/active/wave5-p4-plans-nested-distributed.md`

---

## Verification Commands and Required Evidence

```bash
test -s impl-plans/active/p4-runner-nested-fanout.md \
  && test -s impl-plans/active/p4-distributed-controller-worker.md \
  && wc -l impl-plans/active/p4-runner-nested-fanout.md impl-plans/active/p4-distributed-controller-worker.md \
  && rg -n 'decide_nested_recovery|classify_fanout_branch_state|DispatchMetadata|OperatorCancellation|git_finalization_evidence_invalid|NestedFanout\.lean' impl-plans/active/p4-runner-nested-fanout.md \
  && rg -n 'proves_cancellation_stopped|expected_jobs|allowed_plugins|PolicyBlocked|runtime_finalization_token|DistributedLeaseFence\.lean' impl-plans/active/p4-distributed-controller-worker.md
```
Expected evidence: both files exist and are non-empty, each line count is `< 1000`, and both `rg` checks exit `0`.

---

## Completion Criteria
- [x] `impl-plans/active/p4-runner-nested-fanout.md` written covering nested journal, cross/dynamic/fanout dispatch, loop guard, rerun/history, git finalization, operator cancel, test matrices, and `NestedFanout.lean` traceability.
- [x] `impl-plans/active/p4-distributed-controller-worker.md` written covering controller fencing, W5-DES-01 expected-job stop-proof, W5-DES-02 default-deny worker `allowed_plugins`, two-process worker tests, and `DistributedLeaseFence.lean` traceability.
- [x] Verification command passes with exit status `0` and both files under 1,000 lines.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored both Phase 4 plans with design contracts, test matrices, and Lean traceability.
**Verification**: Required command passed; plans are 117 and 109 lines.
**Tasks In Progress**: Formal review follows in the workflow.
**Blockers**: None.
