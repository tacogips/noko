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
