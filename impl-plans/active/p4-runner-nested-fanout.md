# Nested Runner and Fanout Implementation Plan

**Status**: Ready  
**Design Reference**: [Workflow runner §8](../../design-docs/specs/design-workflow-runner.md#8-nested-runner-fanout-loop-guard-rerun-and-git-finalization-noko-runner-plan-7), §5.2; [decisions D12, D16–D21](../../design-docs/specs/decisions.md)  
**Created / Last Updated**: 2026-11-28

## Scope and dependencies

Implement nested execution in `noko-runner` against pure session interfaces in `noko-session`; persistence belongs to `noko-store-sqlite`. This plan depends on workflow validation, session/store and runner core plans; use their types and atomic publication contracts. It excludes distributed worker implementation and production implementation during this planning wave. Formal traceability: `formal/NokoSpec/Core/NestedFanout.lean`; map journal fencing, branch classification and publication invariants to its theorems during implementation.

## Modules and contracts

Signatures below describe the interface shape; shared domain types and error aliases come from prerequisite plans. No function bodies are prescribed.

### `crates/noko-runner/src/nested/` and `crates/noko-session/src/nested.rs`

```rust
pub enum RecoveryCheckpoint { Prepared, BeforeChildNodeEffect, AfterChildEffect,
    AfterChildNodeResult, ChildTerminalPersisted, ParentIntentPersisted,
    BeforeParentPublication, ParentPublicationPersisted }
pub enum NestedRecoveryDecision { Fence, SyncDeliveredReceipt, ReplayParentDelivery,
    ResumeBranch, SettleLocalBoundary, RequireRecovery, LaunchReservedChild }
pub fn nested_child_session_id(parent: &SessionId, execution: &ExecutionId, branch: &str) -> SessionId;
pub fn decide_nested_recovery(kind: InvocationKind, child_status: ChildStatus,
    terminal_receipt: Option<&TerminalReceipt>, parent_message: Option<&ParentMessage>,
    recovery_reason: Option<&RecoveryReason>) -> NestedRecoveryDecision;
pub trait NestedJournal: Send + Sync {
    async fn reserve(&self, reservation: &NestedReservation) -> Result<()>;
    async fn commit_nested_publication(&self, commit: CommitNestedPublication) -> Result<()>;
    async fn require_nested_invocation_recovery(&self, key: &InvocationKey, reason: RecoveryReason) -> Result<()>;
}
pub fn attach_publication_hooks(request: PublicationRequest, reconciler: RoutingReconciler,
    decider: RoutingDecider, carried: CarriedPayloadFields, hook: PreCommitHook) -> PublicationRequest;
```

- Child ID is `nested-v1-<sha256>` of big-endian `u64` length-prefixed UTF-8 strings `riela.nested-session.v1`, `3`, parent session ID, source execution ID, and branch ID (`cross-workflow`, `dynamic-workflow`, or `fanout-<branch_id>`). Invocation keys use their own three-field encoding; never conflate the two hashes.
- Attach the shared hook, including carried `loopGuardOutcome`, at agent, stdio, plugin, projection, input-filter skip and staged-route replay publication sites. `Prepared` fires strictly after canonical parent/reservation commit; the eight checkpoints follow declaration order. Journal phase precedence is recovery-required, delivered, child-terminal, prepared; a fence prevents later effects.
- Decision precedence: recorded recovery reason fences; delivered parent message synchronizes receipt and is a no-op; terminal receipt replays delivery with failure-return semantics; fanout `Suspended` or `Failed(MaxStepsExceeded)` resumes the same child without a terminal receipt. A running child settles only when local join-boundary and inner-handoff checks both hold, otherwise require recovery and fence. A `Created` child launches from its immutable reservation snapshot. Other statuses must be exhaustively classified without effects in the decision function.
- `NestedRecoveryInterruption`, `FanoutDispatchPending`, and resumable fanout `MaxStepsExceeded` skip `mark_session_failed`, preserving the running parent cursor and journal. Never re-resolve a pinned reservation during recovery.

### `crates/noko-runner/src/crossworkflow.rs`, `dynamic.rs`

```rust
pub fn validate_cross_workflow_targets(workflow: &WorkflowDefinition, resolver: &dyn WorkflowResolver) -> Result<()>;
pub async fn dispatch_cross_workflow(request: CrossWorkflowRequest) -> Result<NestedResult>;
pub async fn dispatch_dynamic(request: DynamicRequest) -> Result<DynamicResult>;
```

- Cross-workflow depth is at most 8. Validate missing resume/join or entry steps, unresolved callee and workflow ID mismatch on fresh/rerun entry only, never resume. Attach `_rielaCrossWorkflow` with `workflowId`, `sessionId`, and `status`.
- On staged dynamic replay check an existing `dynamicWorkflowResult` invalid receipt for the current execution before counting. Count `prior_deliveries` only from earlier `ExecutionCompleted` executions; `prior_deliveries + 1 > max_iterations` yields `BudgetExceeded`. Validate generated definition, stamp emitting node's `agent_sandbox` and `agent_tool_policy` onto every generated agent, clamp timeout and loop iterations to parent bounds, and compute canonical definition digest.
- `OnFailureReturn` produces one idempotent invalid receipt with null child ID and diagnostics, no child or journal row; `OnFailureFail` fails the parent immediately.

### `crates/noko-runner/src/fanout/`

```rust
pub struct DispatchMetadata { pub wave: WaveDescriptor }
pub enum FanoutBranchState { Resumable, Running, Terminal, RecoveryRequired }
pub fn classify_fanout_branch_state(branch: &BranchSnapshot) -> FanoutBranchState;
pub fn build_nested_child_terminal_snapshot(branch: &BranchSnapshot, join: &StepId) -> Result<RootOutput>;
pub async fn dispatch_fanout(request: FanoutRequest) -> Result<FanoutJoin>;
pub fn validate_write_ownership(ownership: &WriteOwnership) -> Result<()>;
```

- Require `items_from` to resolve to a JSON array; `context_from` pointer is at most 1,024 bytes and its value at most 8 MiB. For an empty wave persist the staged checkpoint, publish one idempotent empty `fanoutJoin` with `allBranchesCompleted`, then advance cursor. For `k >= 1`, reserve branches `0..k-2` idempotently and atomically commit `k-1` with cursor advance through `CommitNestedPublication`; save full wave descriptor in `DispatchMetadata`. Recovery reads it without reevaluating expressions.
- Allow `ReadOnly` and `SharedWorkspace`, reject `IsolatedWorkspace`; `DisjointPaths` rejects absolute, unsafe, `..`, and symmetric prefix-overlapping paths. Capture dispatch and per-branch step snapshots when change tracking is enabled and reduce `ChangeEvidence` into the join.
- Bound concurrency with `Semaphore`, `JoinSet`, and `CancellationToken`: `max(1, min(selected.len(), directive.concurrency, req.max_concurrency))`. `FailFast` cancels and drains siblings; `CollectAll` and `CollectPartial` retain their specified outcomes. Use the same classifier for fresh and recovery, testing resumable states before generic terminal status.
- Local branches stop before the join step with `complete_at_stop_before_step = true`. Settle inner invocations before terminalization; persist `completes_root_without_output = true` without discarding `last_exec.accepted_output`. Build `RootOutput` deterministically from the latest delivered join-addressed message, falling back to its accepted payload.

### `crates/noko-runner/src/loop_guard.rs`, `rerun.rs`, `gitfinal.rs`, `operator_cancel.rs`

```rust
pub enum EffectiveConvergencePolicy { Authored(ConvergencePolicy), Default, Disabled, Inactive }
pub fn effective_convergence_policy(input: &LoopPolicyInput) -> EffectiveConvergencePolicy;
pub fn validate_rerun(request: &RerunRequest, source: &SessionSnapshot) -> Result<RerunPlan>;
pub async fn import_accepted_history(plan: &RerunPlan) -> Result<()>;
pub fn validate_git_finalization_evidence(output: &Value, evidence: &[Evidence]) -> Result<()>;
pub struct OperatorCancellation { /* synchronized first-writer-wins latch */ }
impl OperatorCancellation { pub fn cancel(&self, actor: &str, reason: &str) -> bool; }
```

- Default convergence policy is `(4, 2)`; redirect violations to corridor entry as `loop_guard_terminal` with `accept-with-residual-risks`, or emit `loop_stall` without a corridor. Reserve `max(3, corridor.steps.len())` terminal steps and redirect at the reserve. Check `max_session_attempts` on entry and token/wall-clock budgets after steps; emit `budget_exceeded` at most once.
- Validate rerun target and forward reachability over `to_step_id`, `resume_step_id`, and fanout join edges; validate recorded `_rielaInput.communicationIds`, construct time-cut carried inbox and replay `review_finding::replay_variables`. Reject Created/Running sources only when importing evidence/history. Before atomic history import verify `_rielaHistoryContract` SHA-256 4-tuple for Workflow, Payload, Input and Variables.
- For `codex-design-and-implement-review-loop` / `workflow-output`, append compact predecessor evidence to prompts and validate exact `{ "git": {...} }` output against accepted `noko/git-commit` and `noko/git-push` evidence, accepting `vemna/` and `riela/` wire aliases. Require matching lowercase 40/64-hex `commitHash`, `workflowMode`, and applicable `base-branch-integrate` fields. Invalid evidence is `InvalidOutput` prefixed `git_finalization_evidence_invalid:`.
- `OperatorCancellation` records only the first actor/reason, formats `operator_cancelled by <actor>: <reason>`, and cancels the parent token.

## Tasks and status

| Task | Deliverable | Depends on | Status |
|---|---|---|---|
| N1 | Nested reservation, hooks, checkpoints and recovery | Session/store, runner core | NOT_STARTED |
| N2 | Cross-workflow and dynamic dispatch | N1, workflow validation | NOT_STARTED |
| N3 | Fanout wave, ownership, settlement and joins | N1 | NOT_STARTED |
| N4 | Loop guard, rerun/history, git evidence and cancellation | Runner core, session/history | NOT_STARTED |
| N5 | Test matrices and formal traceability | N1–N4 | NOT_STARTED |

## Test matrix and pitfalls

| Area | Required cases |
|---|---|
| Journal | Stable ID vectors including Unicode/length ambiguity; crash at each of eight checkpoints; all six publication sites; fence blocks effects; delivered and terminal replay idempotence; Created snapshot survives changed live resolver. |
| Recovery | Every child status and decision precedence; local running branch with and without both settlement conditions; interrupted parent remains runnable; suspended and max-steps branches resume same ID before terminal classification. |
| Dispatch | Cross depth 8/9 and fresh/rerun versus resume validation; dynamic invalid receipt replay before budget check, earlier completed-only counting, clamp and privilege inheritance, both invalid policies. |
| Fanout | Empty and one/many branch crash replay, stored metadata despite changed expressions, pointer/value boundaries, ownership traversal/prefix overlaps, concurrency bound, all failure policies and sibling drain, change evidence, nested handoff and output fallback. |
| Guards | Corridor/no corridor, reserve boundaries, one budget event; rerun graph/inbox, source status with and without import, each digest mismatch and atomic failure; git aliases/hash mismatch; concurrent cancellation first writer. |

Avoid writing child effects before canonical reservation, treating resumable failure as terminal, or re-evaluating a recovered fanout. Tests must assert persisted state and absence of duplicate effects, not just return values.

## Completion criteria and verification for Phase 4 implementation

- [ ] N1–N5 implemented with all matrix cases and `NestedFanout.lean` invariants traced to tests.
- [ ] Session persistence remains behind the session interface and all atomicity/fencing checks pass.
- [ ] Run `CARGO_TERM_QUIET=true cargo test -p noko-runner` and `CARGO_TERM_QUIET=true cargo test -p noko-session`; run `CARGO_TERM_QUIET=true cargo clippy -p noko-runner -p noko-session --all-targets -- -D warnings` after the relevant crates exist.

## Progress Log

### 2026-11-28
Plan authored; implementation and runtime test execution belong to the subsequent Phase 4 wave.

### 2026-12-01
Added `runner::fanout::plan_wave`, a bounded, deterministic, fail-closed selection foundation using the workflow fanout helpers. Focused planner tests cover empty and nonempty input, dependency-ready ordering, concurrency limits, and ambiguous identities. N3 remains NOT_STARTED for production execution: no child dispatch or join-boundary settlement, durable wave publication or recovery, join receipt, failure policy handling, or SQLite reopen test has been implemented by this foundation. N1 remains a prerequisite. The production route and Array Gather adapter integration remain follow-up work.

### 2026-12-01 — durable join storage
Added a SQLite-specific, exact workflow/session/source-execution/group wave and join contract with immutable preparation, bounded canonical batch receipts, terminal journal checks, and idempotent publication/read across reopen. The focused tests cover partial and empty waves, replay, identity conflicts and a single persisted join. The runner still needs dispatch, local settlement, and integration with these write APIs; the adapter still needs a trusted session/execution binding and read integration. N1–N5 and their existing completion criteria remain open.

### 2026-12-01 — claimed empty-wave runner integration
The runner now routes an authored empty fanout through planning and claim-fenced durable wave preparation, then atomically completes the source and delivers the join to the pinned destination. A real runner test interrupts after preparation, reopens SQLite, and resumes without repeating the source or duplicating delivery. Legacy waves remain readable; claimed settlement requires a pinned destination and rejects a different cursor. Nonempty waves, branch journal execution and outcome policies, cancellation and recovery of branches, ownership/change tracking, and external waves remain open and fail closed. N1–N5 and their completion criteria remain open.

### 2026-12-01 — claimed local branch journal prerequisite
A separate local-wave contract preserves each planner item and concrete deterministic reservation, instead of treating arbitrary items as Array Batch receipts. SQLite pins the exact running parent snapshot and plan, then checks the current active claim and generation on reservation and terminal recording. Generic `NestedInvocationStore` mutations reject pinned local keys. Reopen/replay, divergent plan and receipt, stale generation, and a single reservation are covered by a SQLite test. This does not implement child dispatch, join publication, or production nonempty execution; the legacy Array Batch join cannot consume this local plan yet.

For the next Runner integration: (1) obtain the exact active, staged parent snapshot and active claim; (2) call `plan_wave` and `local_journal_wave` once with that parent, source execution and authored join; (3) call `pin_local_fanout` before any child effect and retain the exact returned plan and parent snapshot for recovery; (4) call `reserve_local_fanout` for each pinned key and reuse terminal entries rather than dispatching them; (5) execute only supported local children under their own lifecycle and persist each terminal child snapshot; (6) call `settle_local_fanout` with the matching typed receipt, replaying the same receipt after interruption; (7) only after all entries are terminal, integrate a claim-fenced local join publication and apply the authored policies. The current `settle_fanout` handles the legacy batch/empty wave only and must not be used for local-wave joins. On recovery call `load_local_fanout` with the same active parent snapshot, source execution and group to recover the exact pinned plan without re-evaluating input. N1–N5 remain open.

### 2026-12-01 — partial claimed local join settlement
Added a claim-fenced SQLite publication operation for a pinned nonempty local wave whose children are all completed at the pinned join. It checks the staged parent, active generation, settled source proof, cancellation, terminal receipt digests, child snapshots and settled inner invocations, then atomically delivers the join, advances the parent and releases the active attempt. Mixed outcomes fail closed because the authored policy is not yet pinned. A focused SQLite regression exercises incomplete and stale publication rejection and reopening. The Runner can now recover a previously pinned wave, settle already-completed child snapshots and invoke this publication without replaying child effects. It still cannot create or drive local children, or implement bounded concurrency and cancellation, mixed outcome policies, and the requested real Runner reopening regression. N1–N5 remain open.

### 2026-12-01 — partial local child admission
Added an atomic, claim-fenced operation that reserves a pinned local branch and creates its child snapshot together, retaining the immutable initial snapshot for replay and rejecting a divergent initial snapshot. The SQLite journal test exercises stale admission, identical and divergent replay, and reopening after the child progresses. This capability is not yet called by the Runner: a child execution claim and a pinned branch entry/input contract are still required before dispatch can safely run child effects under generation changes. The remaining Runner work and N1–N5 criteria above stay open.

### 2026-12-01 — linked local child claims
Pinned the branch entry and authored input in the local wave and admission record, and linked the claimed child to the active parent generation. SQLite checks the parent chain when authorizing child claim operations and supports re-admission of settled durable progress under a new parent generation. Focused coverage fences the parent, reopens SQLite, rejects stale child saves and transfers, and re-admits a published child execution. A normally claimed child Runner also executes a synthetic adapter. A staged-parent recovery API supports the storage transition, but the production Runner does not yet invoke it. The Runner still does not consume the pinned input or start at an arbitrary branch entry, so fresh production fanout dispatch remains fail-closed. A driver already dispatched before a parent fence cannot be revoked by the transactional admission check; concurrency and cancellation coordination remain necessary. Bounded concurrency and mixed-outcome failure policies also remain open. N1–N5 remain incomplete.

### 2026-12-01 — partial staged-parent recovery integration
Added a claimed-store operation that loads the pinned wave and reactivates its settled parent attempt in one transaction, and wired the runner's pinned-wave settlement to use it after a replacement claim is reserved. Running snapshots retain their exact persisted timestamp on startup, and the trusted route's branch entry must match the pinned wave. Fresh nonempty dispatch is still disabled: a trusted child-claim binding, arbitrary pinned entry, stop-before-join boundary, and the production synthetic reopen/no-replay test remain necessary. Failure policies and concurrent execution remain unsupported; N1–N5 remain incomplete.

### 2026-12-01 — local fanout execution bridge
Added claim-bound sequential local child execution with deterministic initial snapshots, a stop-before-join boundary, and recovery of a settled parent claim before pinning. Synthetic SQLite coverage exercises two branches, publication failure and reopen without replay, admission/bind failure recovery, failed-child staging, and the default unsupported capability. Remote and nested fanout, mixed outcomes, parallel policies, and interrupted child attempts remain fail-closed. N1–N5 and the broader matrix remain incomplete.
