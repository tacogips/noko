# IMPL-04B Wave 5: Nested/Fanout Runner, Loop Guard, Rerun, Git Finalization, and Full E1 Harness (noko-runner Part 2)

**Plan ID**: `p4b-09-noko-runner-nested-fanout-e1`
**Status**: Ready
**Parent Umbrellas**: `impl-plans/active/p4-runner-nested-fanout.md` (N1–N5), `impl-plans/active/p4-runner-core.md` (R5 E1 harness)
**Depends On**: `p4b-08-noko-runner-core-watchdog`
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §7.1–7.2, §8.1–8.4, §9.3); `design-docs/specs/decisions.md` (`D12`, `D15`, `D18`, `D19`, `D20`, `D21`); `formal/NokoSpec/Core/NestedFanout.lean`

---

## 1. Intent, Context, and Ownership

Complete `crates/core/noko-runner` by adding nested execution, cross-workflow/dynamic/fanout dispatch, loop convergence guard & gate-aware terminal reserve, rerun/preserved history import, git finalization evidence validation, operator cancellation, and the complete real-SQLite + real-memory + `FakeClock` + real-`noko-distributed` E1 integration harness in `crates/core/noko-runner/tests/e1_harness.rs`:

1. Nested invocation recovery (`nested/{mod,recovery,hooks}.rs`): deterministic `nested-v1-<sha256>` child session IDs, universal publication hook wiring across all 6 publication sites, 8 ordered `RecoveryCheckpoint` hooks (`Prepared` strictly after canonical parent+reservation commit), pure `decide_nested_recovery` consuming atomic `NestedInvocationStore` (`require_recovery`, `record_child_terminal`, `commit_nested_publication`, `IMPL-04B-DR-02`), and runnable-parent preservation on interruption.
2. Cross-workflow (depth `<= 8`, fresh/rerun-only callee validation, `_rielaCrossWorkflow`) and dynamic workflow dispatch (existing invalid-receipt staged replay before iteration count, completed-only `prior_deliveries`, `resolve_dynamic_temporary_with_payloads` privilege stamping & clamping, `OnFailureReturn` vs `OnFailureFail`).
3. Fanout execution (`fanout/{mod,wave,ownership,settlement}.rs`): `items_from`/`context_from` validation, empty-wave idempotent `fanoutJoin`, `k >= 1` idempotent `0..k-2` reserve + atomic `k-1` `commit_nested_publication` with `DispatchMetadata`, write ownership (`ReadOnly`/`SharedWorkspace`/`DisjointPaths`, rejecting `IsolatedWorkspace`), `ChangeEvidence` reduction, bounded concurrency (`Semaphore` + `JoinSet` + `CancellationToken`), `FailFast`/`CollectAll`/`CollectPartial`, unified `classify_fanout_branch_state` testing resumable states BEFORE terminal states, and local join-boundary settlement (`stop_before_step_id`, `complete_at_stop_before_step`, `completes_root_without_output`, deterministic `RootOutput`).
4. Loop guard & gate-aware terminal-step reserve (`select_definition_terminal_corridor` / `evaluate_terminal_corridor_reserve` from `noko-loop`), rerun/carried inbox/`_rielaHistoryContract` 4-tuple SHA-256 verification + atomic history import, `codex-design-and-implement-review-loop`/`workflow-output` git finalization evidence validation, and thread-safe first-writer-wins `OperatorCancellation`.
5. Full `tests/e1_harness.rs` combining real `WorkflowRunner`, real `noko-store-sqlite::SqliteStore`, real `noko-memory::store::MemoryStore`, `FakeClock`, and `noko-distributed` (`QueuedNodeExecutor` + `FileJobController` + `WorkerExecutor` verifying placed-workflow `ValidatedStep.plugin_target` preservation, omission, and drift per `IMPL-04B-DR-04`).

### Write Ownership

- **writePaths**: `crates/core/noko-runner/src`, `crates/core/noko-runner/tests`, `impl-plans/active/p4b-09-noko-runner-nested-fanout-e1.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, or any crate outside `crates/core/noko-runner/`.
- Do NOT introduce `noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`, `noko-memory`, or `noko-bot` into `crates/core/noko-runner/src/` (use `[dev-dependencies]` ONLY inside `crates/core/noko-runner/tests/`).
- Do NOT re-resolve a pinned nested reservation from a live workflow resolver during recovery.
- Do NOT mark a resumable fanout branch (`Suspended` or `Failed(MaxStepsExceeded)`) terminal or invoke `record_child_terminal` on it.
- Do NOT use the graph-only `select_terminal_corridor` for loop guard or terminal reserve; MUST use `noko_loop::corridor::{select_definition_terminal_corridor, evaluate_terminal_corridor_reserve}` so review gates are excluded.
- Do NOT use `unsafe`, `std::env` in `src/`, or `"gateway"` in diagnostics; keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Atomic nested store traits & models: `crates/core/noko-session/src/store.rs:NestedInvocationStore`, `crates/core/noko-session/src/model.rs:{NestedInvocation, InvocationKey}`.
- Fanout & dynamic helpers: `crates/core/noko-workflow/src/fanout.rs`, `crates/core/noko-workflow/src/resolve.rs:{resolve_dynamic_temporary, resolve_dynamic_temporary_with_payloads}`.
- Gate-aware corridor & convergence & budget: `crates/core/noko-loop/src/{corridor.rs, convergence.rs, policy.rs, budget.rs}`.
- Runner core & watchdog from Wave 4: `crates/core/noko-runner/src/{runner.rs, dispatch/mod.rs, stall/mod.rs}`.
- Formal proofs: `formal/NokoSpec/Core/NestedFanout.lean`.
- Umbrella specification: `impl-plans/active/p4-runner-nested-fanout.md`.

---

## 3. Deliverables and Contracts

Add submodules under `crates/core/noko-runner/src/` (`nested/{mod,recovery,hooks}.rs`, `crossworkflow.rs`, `dynamic.rs`, `fanout/{mod,wave,ownership,settlement}.rs`, `loop_guard.rs`, `rerun.rs`, `gitfinal.rs`, `operator_cancel.rs`) and wire them into `lib.rs` and `runner.rs` (keeping every file `< 1000` lines):

### 3.1 Nested Recovery, Hooks, and Checkpoints (`nested/{mod,recovery,hooks}.rs`)

- `nested_child_session_id(parent: &SessionId, execution: &ExecutionId, branch: &str) -> SessionId`: `nested-v1-<sha256>` over big-endian `u64` length-prefixed UTF-8 strings `"riela.nested-session.v1"`, `"3"`, `parent`, `execution`, `branch` (`"cross-workflow"`, `"dynamic-workflow"`, `"fanout-<branch_id>"`) — distinct from `InvocationKey::derive`.
- `RecoveryCheckpoint::{Prepared, BeforeChildNodeEffect, AfterChildEffect, AfterChildNodeResult, ChildTerminalPersisted, ParentIntentPersisted, BeforeParentPublication, ParentPublicationPersisted}` firing in exact declaration order (`Prepared` strictly after canonical parent+reservation commit).
- `attach_publication_hooks`: single shared helper wiring `RoutingReconciler`, `RoutingDecider`, carried `loopGuardOutcome`, and `PreCommitHook` across all 6 publication sites (agent, stdio, plugin, projection, input-filter skip, staged-route replay).
- Pure `decide_nested_recovery(kind, child_status, terminal_receipt, parent_message, invocation) -> NestedRecoveryDecision`:
  - `invocation.is_fenced()` (including legacy fenced rows lacking `recovery_reason`) -> `Fence`.
  - Delivered `parent_message` -> `SyncDeliveredReceipt` (no-op).
  - Terminal receipt present -> `ReplayParentDelivery`.
  - Fanout `Suspended` or `Failed(MaxStepsExceeded)` -> `ResumeBranch`.
  - `Running` without terminal receipt -> `SettleLocalBoundary` ONLY if local fanout branch satisfies join-boundary + all inner nested handoffs delivered; else `RequireRecovery` (persisting `require_recovery(key, reason)`).
  - `Created` -> `LaunchReservedChild` from immutable reservation callee payload.
- Runnable-parent preservation: `NestedRecoveryInterruption`, `FanoutDispatchPending`, and resumable fanout `MaxStepsExceeded` skip `mark_session_failed`.

### 3.2 Cross-Workflow, Dynamic Workflow, and Fanout (`crossworkflow.rs`, `dynamic.rs`, `fanout/*`)

- `validate_cross_workflow_targets` (fresh/rerun only, never resume), max depth `8`, `_rielaCrossWorkflow: { workflowId, sessionId, status }`.
- `dispatch_dynamic`: staged invalid-receipt check before iteration count; completed-only `prior_deliveries` (`prior_deliveries + 1 > max_iterations` -> `BudgetExceeded`); `resolve_dynamic_temporary_with_payloads` enforcing emitting node's `agent_sandbox`, `agent_tool_policy`, and clamped `timeoutMs`/`maxLoopIterations`; `OnFailureReturn` single idempotent invalid receipt (null child ID, zero journal rows) vs `OnFailureFail`.
- `fanout/`: `validate_write_ownership` (allowing `ReadOnly`/`SharedWorkspace`/`DisjointPaths` with safe non-overlapping paths, rejecting `IsolatedWorkspace`), `DispatchMetadata { wave }` persisted on reservation and read directly on recovery without re-evaluating expressions, empty-wave idempotent `fanoutJoin`, `k >= 1` branches `0..k-2` idempotently reserved + `k-1` committed atomically with cursor advance via `commit_nested_publication`, bounded `max(1, min(selected.len(), directive.concurrency, req.max_concurrency))` via `Semaphore`/`JoinSet`/`CancellationToken`, `FailFast` sibling cancel+drain, `CollectAll`/`CollectPartial`, unified `classify_fanout_branch_state` (`Suspended`/`Failed(MaxStepsExceeded)` checked BEFORE terminal), `ChangeEvidence` reduction, and local join-boundary settlement (`build_nested_child_terminal_snapshot` preferring latest join-addressed message then `last_exec.accepted_output`).

### 3.3 Loop Guard, Rerun, Git Finalization, and Operator Cancellation (`loop_guard.rs`, `rerun.rs`, `gitfinal.rs`, `operator_cancel.rs`)

- `loop_guard.rs`: delegates to `noko_loop::policy::effective_convergence_policy` (`Default(4, 2)`), `noko_loop::corridor::evaluate_terminal_corridor_reserve` (gate-aware, excluding `loop.gates[].stepId` and `StepRole::ReviewGate`), `loop_guard_terminal` (`accept-with-residual-risks`) vs `loop_stall`, reserve `max(3, corridor.steps.len())` (`terminal-step-reserve`), and single-trigger `budget_exceeded`.
- `rerun.rs`: forward reachability over `to_step_id`/`resume_step_id`/`join_step_id`, `_rielaInput.communicationIds` validation, time-cut carried inbox, `Created`/`Running` source rejected ONLY when importing evidence/history, `review_finding::replay_variables`, `_rielaHistoryContract` SHA-256 4-tuple (`Workflow`, `Payload`, `Input`, `Variables`) verification before atomic `import_accepted_history`.
- `gitfinal.rs`: scoped to `codex-design-and-implement-review-loop` / `workflow-output`; appends compact predecessor evidence and validates `{ "git": { ... } }` against accepted `noko/git-commit` & `noko/git-push` (accepting `vemna/`/`riela/` wire aliases) with matching 40/64 lowercase hex `commitHash`, `workflowMode`, and `base-branch-integrate` fields (`InvalidOutput` prefixed `git_finalization_evidence_invalid:`).
- `operator_cancel.rs`: synchronized first-writer-wins latch formatting `operator_cancelled by <actor>: <reason>` and cancelling parent `CancellationToken`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Never call `record_child_terminal` for `Suspended` or `Failed(MaxStepsExceeded)` fanout branches.
  - Never conflate `nested_child_session_id` with `InvocationKey::derive` (test Unicode/length-prefix ambiguity explicitly).
  - Never fire `RecoveryCheckpoint::Prepared` before canonical parent+reservation commit.
  - Keep `tests/` files split (`tests/nested_fanout.rs`, `tests/guards_rerun_git.rs`, `tests/e1_harness.rs`) so every test file stays `< 1000` lines.
- **Test cases (`crates/core/noko-runner/tests/{nested_fanout,guards_rerun_git,e1_harness}.rs`, input -> expected)**:
  - Journal & recovery (`NestedFanout.lean` traceability + `IMPL-04B-DR-02`): stable `nested-v1-<sha256>` vectors with Unicode/length ambiguity; crash at all 8 checkpoints; all 6 publication sites carry `loopGuardOutcome`; fence blocks post-fence effects; legacy fenced row without `recovery_reason` still fences; atomic `record_child_terminal` rollback leaves neither phase nor receipt; `Created` reservation survives changed live resolver; resumable `Suspended`/`MaxStepsExceeded` fanout branches resume same `child_session_id`.
  - Cross-workflow & dynamic: depth 8 succeeds, depth 9 fails; fresh/rerun vs resume validation; staged invalid dynamic receipt replayed before iteration count; completed-only `prior_deliveries`; privilege inheritance & timeout/loop clamping; `OnFailureReturn` vs `OnFailureFail`.
  - Fanout: empty and `k >= 1` crash replay; recovery uses persisted `DispatchMetadata` despite changed expressions; `context_from` > 1024B / > 8 MiB rejected; `IsolatedWorkspace` & overlapping `DisjointPaths` rejected; concurrency bound; `FailFast` cancels & drains siblings; `CollectAll`/`CollectPartial`; `ChangeEvidence`; local join-boundary settlement & inner-handoff gating.
  - Loop guard, rerun, git finalization, operator cancel: gate-dependent corridor returns `None` (`loop_stall`) while gate-free corridor redirects (`loop_guard_terminal`) and enforces `terminal-step-reserve`; single `budget_exceeded`; rerun reachability, source status with/without import, each `_rielaHistoryContract` 4-tuple digest mismatch; git finalization `noko/`/`vemna/`/`riela/` aliases & hash mismatch (`git_finalization_evidence_invalid:`); concurrent `OperatorCancellation` first-writer-wins.
  - Full E1 harness (`tests/e1_harness.rs` with real `SqliteStore` + `MemoryStore` + `FakeClock` + `noko-distributed`): all 4 SQLite reopen boundaries (suspension, staged publication replay, unaccepted running orphan, retryable failed step), no-deadline D18 watchdog escalation + reopen, placed workflow plugin end-to-end verifying `ValidatedStep.plugin_target` preservation + missing-descriptor rejection + version/digest drift rejection (`IMPL-04B-DR-04`), and confirmation that child tasks and locks are released cleanly.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-runner --all-targets --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-runner -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-runner --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-runner --locked`
- `CARGO_TERM_QUIET=true cargo tree --locked --all-features -p noko-runner -e normal` -> confirms zero `noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`, `noko-memory`, `noko-bot`.

### Completion Criteria

- [ ] Nested recovery, cross-workflow, dynamic, fanout, loop guard, rerun/history, git finalization, and operator cancellation implemented in `crates/core/noko-runner/src/`
- [ ] `tests/e1_harness.rs` passes all 4 SQLite reopen boundaries, D18 watchdog escalation, placed preflight-target end-to-end checks (`IMPL-04B-DR-04`), and leak assertions using `[dev-dependencies]` only
- [ ] Zero SQLite/memory/bot in `noko-runner` normal dependency tree; every `.rs` file `< 1000` lines, `unsafe_code = "forbid"`, zero `std::env` in `src/`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §7–§9, `IMPL-04B-DR-02`, `IMPL-04B-DR-04`), `impl-plans/active/{p4-runner-nested-fanout,p4-runner-core}.md`, and `formal/NokoSpec/Core/NestedFanout.lean`.
- Pending Wave 5 execution after `p4b-08-noko-runner-core-watchdog`.
