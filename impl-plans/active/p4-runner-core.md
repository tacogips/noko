# Phase 4 Runner Core Implementation Plan

**Status**: Ready  
**Design Reference**: `design-docs/specs/design-workflow-runner.md` §§2, 7, 11–13; `design-docs/specs/design-node-stall-recovery.md`  
**Created / Last Updated**: 2026-11-28

## Scope and dependencies

Implement the `noko-runner` core using pure session and workflow interfaces. Nested/fanout and distributed internals belong to their respective plans; watchdog details belong to `p4-node-stall-recovery.md`. `noko-store-sqlite`, `rusqlite`, concrete `noko-memory` stores and bot crates must never appear in normal runner dependencies: Cargo features cannot enforce isolation under feature unification (D19, U-P4-08). E1 concrete integrations are dev-dependencies only. Legacy addon aliases are accepted only at deserialization (D16/D20); kaiba and standalone Apple commands are excluded.

| Task | Deliverables | Depends on | Status |
|---|---|---|---|
| R1 | `runner.rs`, `preflight.rs`, `entry.rs` | workflow/session contracts | NOT_STARTED |
| R2 | `dispatch/{mod,agent,stdio,plugin,projection,sleep}.rs` | R1, executor interfaces | NOT_STARTED |
| R3 | `supervisor.rs`, `cancel.rs` | R1, watchdog plan | NOT_STARTED |
| R4 | `prompt_guard.rs`, `memory.rs`, `activity.rs` | R1, injected stores | NOT_STARTED |
| R5 | `scenario.rs`, `tests/e1_harness.rs` | R1–R4 | NOT_STARTED |

Module paths are relative to `crates/noko-runner/src/`, except the external integration test. Group dispatch files as submodules of one dispatch module. Types below are interface targets; use existing domain errors and IDs from their owning crates.

## R1: entry, preflight and lifecycle

```rust
pub struct WorkflowRunner { /* injected session store, executors, clock and observers */ }
pub trait SessionExecutionAdmission: Send + Sync {
    async fn admit(&self, request: &RunRequest) -> Result<(), RunnerError>;
}
pub enum StepBudgetSource { Cli, ComputedDefault }
pub struct StepBudget { pub limit: usize, pub source: StepBudgetSource }
pub async fn run(&self, request: RunRequest) -> Result<RunResult, RunnerError>;
pub fn preflight(request: &RunRequest) -> Result<ValidatedRun, RunnerError>;
```

Before any store mutation, run `DefaultValidator`, `requirements::unsupported_features`, mutually exclusive fresh/resume/rerun checks, field-local request stall validation and resolved per-step cross-field validation including `req.stall_recovery`. Resolve explicit `max_steps` as `Cli`; otherwise use `max(1, steps.len() + effective_max_loop_iterations)` as `ComputedDefault`. Evaluate optional `SessionExecutionAdmission` before persisting `Created`, or atomically roll back rejection: zero orphan rows (U-P4-05). After entry and pre-resume recovery, check budget at each step; replay staged publication before fresh dispatch and advance only after hooks settle. Notify `RunEndObserver` and return `RunResult` on termination. Maintain idempotent staged replay; do not charge it as a new attempt.

## R2: dispatch and authorization

```rust
pub enum AuthorizedPluginTarget {
    Builtin { canonical_id: String },
    ManifestAction { package_id: String, action_name: String, version: String, integrity_digest: String },
}
pub trait PluginResolver: Send + Sync {
    async fn execute(&self, target: &AuthorizedPluginTarget, request: PluginRequest) -> Result<NodeOutcome, RunnerError>;
}
pub trait DistributedNodeExecutor: Send + Sync {
    async fn execute(&self, execution_key: &str, request: PlacedRequest) -> Result<NodeOutcome, RunnerError>;
}
pub trait StdioNodeExecutor: Send + Sync {
    async fn execute(&self, request: StdioRequest) -> Result<NodeOutcome, RunnerError>;
}
```

Preflight binds a unique enabled action identity to each validated step. Reject missing, disabled, ambiguous, version or integrity mismatches before spawn, and verify the bound identity at invocation; never resolve again from an unverified bare name (W5-DES-04). Plugin dispatch derives deterministic operation ID, projects attachments and performs best-effort `FinalizationAcknowledger` and `TerminalRecorder` calls. Agent dispatch resolves variants, output contract, tool policy, injected `RuntimeEnv` and validation retries; apply `BotContext.force_read_only_sandbox` to the execution copy only. Evaluate loop process policy before command/container `StdioNodeExecutor`. Projection is controller-only; sleep uses injected `Clock` deadline. Placement always routes to `DistributedNodeExecutor` using `<session_id>/<step_execution_id>`; unavailable placement fails, never silently runs locally.

## R3: supervision and cancellation

```rust
pub struct StepSupervisor { /* injected clock and retry policy */ }
pub async fn execute_monitored_step_attempt(context: AttemptContext) -> Result<NodeOutcome, RunnerError>;
pub fn is_run_cancellation(run_token: &CancellationToken) -> bool;
pub async fn finalize_cancellation(context: FinalizationContext) -> Result<(), RunnerError>;
```

Every Agent and Stdio attempt passes through monitored execution; enabled watchdog runs independently of deadline/retry. A `StepSupervisor` wraps steps with `deadline_ms` or `retry`, using `CancellationToken`, `JoinSet`, `tokio::select!` and injected `Clock`. Race precedence is parent cancellation > expired supervisor deadline > normal completion > watchdog claim. Drain and join every spawned child before return or replacement (U-P4-04). Only the parent run token defines `is_run_cancellation`. Finalization runs outside cancelled tokens: handover trigger (`stalled`, `leaseLost`, `cancelled`) > operator `CancellationReason` > mapped error. If terminal persistence fails log `riela.workflow.finalize.failure` and emit `session_completed` from an in-memory snapshot.

## R4: prompt guard, memory and activity

```rust
pub fn guard_prompt(prompts: &ComposedPrompts, context: &PromptGuardContext) -> Result<ComposedPrompts, RunnerError>;
pub fn effective_node_memories(workflow: &Workflow, step: &Step, payload: &NodePayload) -> Vec<MemoryDeclaration>;
pub async fn record_memory_inbox(store: &dyn MemoryStore, context: &MemoryContext) -> Result<(), RunnerError>;
pub async fn record_memory_outbox(store: &dyn MemoryStore, context: &MemoryContext, outcome: &NodeOutcome) -> Result<(), RunnerError>;
```

Budget UTF-8 bytes as `system.len() + fresh.len().max(resumed.len())`, using node override, defaults override, then 400,000. Spill only local unsandboxed unrestricted CLI agents; choose smallest candidate >= 4096 bytes covering excess, else largest, until within budget. Validate session/step as single safe path components. Use `PinnedRoot` and `O_NOFOLLOW`, mode `0600`, at `<workdir>/tmp/riela-prompt-spill/<sessionId>/<stepId>/<sha256>.json`; differing existing content is `PolicyBlocked`. Limit stub preview to 256 extended grapheme clusters and reapply `BotContext.memory_block` after every compaction.

Merge declarations first-seen by memory ID: matching node registry, matching workflow nodes, payload, workflow memories; lower precedence fills only unset optional fields. Root precedence is request > `workflowInput.memoryRoot` > variables > `NOKO_MEMORY_ROOT` > `VEMNA_MEMORY_ROOT` > `RIELA_MEMORY_ROOT` > workspace `.noko/memory` (legacy fallback). Anchor relative roots to workspace and reject symlink or `..` escape. Exclude the six built-in memory plugins (`chat-persona-memory-read`, `chat-persona-memory-write`, `memory-save`, `memory-update`, `memory-load`, `memory-search`) in `noko/`, `vemna/`, `riela/`, and empty declarations. Register metadata and write sanitized inbox before dispatch and outbox after success **or terminal failure** through injected `MemoryStore`; include workflow/session/step/node/execution linkage and success output or failure reason. Cap depth 6, items 20, strings 2000 characters; guidance uses `noko memory ...`.

Activity order is `record_step_execution` -> `recorder.step_started` -> `RunEvent::StepStarted` -> receipted `BackendEvent` -> `recorder.settle` exactly once. Never forward backend activity before the store receipt succeeds.

## R5: scenario and E1 harness

```rust
pub struct ScenarioAdapter { /* per-node scripted responses and consumption */ }
pub enum ScenarioMode { Strict, Fallback }
pub fn scenario_index(consumed: usize, execution_index: usize, attempt: usize) -> usize;
```

Use `max(consumed + 1, max(1, execution_index + attempt - 1))`; cover per-node arrays/objects, strict/fallback behavior, forced provider errors and usage events. `crates/noko-runner/tests/e1_harness.rs` combines the real runner, `noko-store-sqlite::RuntimeStore`, `noko-memory`, and `FakeClock` using dev-dependencies. Exercise four reopened SQLite boundaries: suspension, staged publication replay, unaccepted running orphan and retryable failed step. Include no-deadline watchdog escalation and reopen, and assert child processes and locks are released.

## Test matrix and pitfalls

| Area | Required cases and assertions |
|---|---|
| Preflight | invalid entry combinations, unsupported feature and resolved/request stall invalidity cause zero mutation; admission rejection leaves no `Created` row; explicit/default budget including empty graph |
| Dispatch | all node kinds, sandbox copy unchanged, validation retry, stable operation ID and attachments; missing/disabled/ambiguous/version/integrity mismatch rejected before spawn; distributed failure never falls back |
| Supervision | simultaneous cancellation/deadline/completion/watchdog precedence, no retry/deadline watchdog activation, drained tasks and no leaked child processes; terminal persistence failure emits snapshot |
| Prompt/memory | UTF-8 byte limits, grapheme preview, spill selection/collision/symlink/traversal, forbidden sandbox spill, post-compaction memory; merge and every root precedence, exclusion aliases, inbox and failure outbox with sanitization |
| Scenario/E1 | index boundaries, strict/fallback, errors/usage; four reopen paths, staged replay idempotency, watchdog escalation, process/lock leaks |

`formal/NokoSpec/Core/RunnerCore.lean` traces budget bounds, race precedence, staged replay idempotency, and spill termination/bounds. Compare implementation tests with its modeled assumptions; Lean proofs do not replace runtime integration tests.

## Verification for implementation phase

```sh
CARGO_TERM_QUIET=true cargo tree -p noko-runner -e normal
CARGO_TERM_QUIET=true cargo test -p noko-runner
CARGO_TERM_QUIET=true cargo clippy -p noko-runner --all-targets -- -D warnings
```

Inspect the normal dependency tree for absence of SQLite, concrete memory stores and bot crates in standalone and combined workspace builds; run E1 tests with real dev dependencies. Add the combined-build tree invocation when workspace wiring is available. Verify targeted format checks and watchdog plan gates in that implementation phase.

## Completion criteria

- [ ] R1–R5 interfaces, invariants and test matrix implemented with no production storage/bot dependency.
- [ ] Unit and E1 integration tests pass, including four reopen boundaries and leak checks.
- [ ] Normal dependency trees, clippy and formatting checks pass; formal traceability reviewed.

## Progress Log

### 2026-11-28
Plan authored; implementation and its verification remain for the Phase 4 coding wave.
