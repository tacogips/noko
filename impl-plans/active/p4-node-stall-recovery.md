# Phase 4 Node Stall Recovery Implementation Plan

**Status**: Ready  
**Design Reference**: `design-docs/specs/design-node-stall-recovery.md` §§1–11; `design-docs/specs/design-workflow-runner.md` §§7, 11–13; decisions D18 and D21  
**Created / Last Updated**: 2026-11-28

## Scope and dependencies

Implement the built-in watchdog across workflow policy validation, session event contracts and runner execution. Runner core and its monitored-attempt seam are specified in `p4-runner-core.md`; session persistence and workflow validation are coordinated with their owning plans. No schema change is required for recovery. The plan tracks U-P4-01 through U-P4-04, U-P4-10 and W5-DES-05. Production implementation is deferred to Phase 4.

| Task | Deliverables | Depends on | Status |
|---|---|---|---|
| W1 | `noko-workflow` policy, validation and resolution | workflow model | NOT_STARTED |
| W2 | `noko-runner/src/stall/{decision,progress}.rs` | W1 | NOT_STARTED |
| W3 | `noko-runner/src/stall/watchdog.rs`, `noko-session` events | W2, monitored attempt | NOT_STARTED |
| W4 | `noko-runner/src/stall/{resume,handover}.rs` | W3, session store | NOT_STARTED |
| W5 | fake-clock unit and integration tests | W1–W4 | NOT_STARTED |

## W1: policy and three validation boundaries

```rust
pub enum StallStrategy { Nudge, Rerun }
pub struct StallRecoveryPolicy {
    pub enabled: Option<bool>, pub check_interval_seconds: Option<u64>,
    pub stall_threshold_seconds: Option<u64>, pub nudge_grace_seconds: Option<u64>,
    pub strategy: Option<StallStrategy>, pub nudge_prompt: Option<String>,
    pub max_nudges: Option<u32>, pub max_handover_restarts: Option<u32>,
    pub handover_prompt_template: Option<String>,
}
pub fn resolve_stall_recovery(defaults: Option<&StallRecoveryPolicy>, node: Option<&StallRecoveryPolicy>, step: Option<&StallRecoveryPolicy>, request: Option<&StallRecoveryPolicy>) -> ResolvedStallPolicy;
```

Merge fields in precedence request > step > node > workflow defaults > built-ins. Defaults: disabled, check 30s, threshold 180s, grace 90s, nudge strategy, prompt `continue`, max nudges 2, shared max restarts 2, built-in handover template. Serialize camelCase and omit absent overrides. Raw JSON rejects unknown keys and incorrect strict types; typed validation enforces interval and threshold >= 5, grace >= 1, nonnegative counters, valid strategy, nonblank prompt and valid nonempty template even when disabled. Materialization copies node policy to `NodeRef`, including synthesized steps. Semantic validation resolves each materialized step and requires threshold >= interval, not an isolated defaults pair that every step overrides. Request preflight repeats field-local and fully resolved cross-field validation including request overrides before store mutation, returning `InvalidWorkflow` on failure.

## W2: pure decisions and progress

```rust
pub enum StallAction { None, ResetNudges, Nudge, Rerun, HandoverRestart, FailStalled }
pub struct StallState {
    pub idle_seconds: u64, pub idle_since_last_nudge_seconds: u64,
    pub consecutive_nudges: u32, pub handover_restarts: u32,
    pub supports_follow_up: bool, pub progress_since_last_nudge: bool,
}
pub fn decide_stall_action(policy: &ResolvedStallPolicy, state: &StallState) -> StallAction;
pub fn decide_delivery_failure_action(policy: &ResolvedStallPolicy, state: &StallState, progressed_during_send: bool) -> StallAction;
pub trait WorkspaceFingerprintProbe: Send + Sync {
    async fn fingerprint(&self, context: &ProbeContext) -> Result<Option<String>, ProbeError>;
}
```

Mirror `formal/NokoSpec/Core/NodeStallWatchdog.lean` exactly. Disabled returns None. With a nudge streak, progress resets; otherwise preserve None until grace expires, then nudge if eligible, else handover restart if below shared cap, else fail stalled. Without a streak, preserve None until threshold, then nudge if eligible, else rerun if below cap, else fail. Thus cap exhaustion never overrides pre-threshold or pre-grace preservation. Both replacement types charge the same cap; only delivered nudges count and never exceed max.

Track monotonically increasing non-heartbeat backend sequence and timestamp plus optional workspace fingerprint. Poll the injected probe with bounded non-blocking timeout on each tick for workspace-writing nodes (U-P4-02); probe failure cannot block execution. Bind follow-up only to nonempty observed `BackendSessionId`, never `ExecutionId`; absent binding or unsupported adapter means no follow-up. Immediately before sending preserve `(pre_send_seq, pre_send_fingerprint)` across success, error and delivery-only timeout. Any subsequent changed sequence or fingerprint during delivery or grace resets consecutive nudges without restart charge, even at cap. For error/timeout with no progress, `decide_delivery_failure_action` selects fail at cap, otherwise handover if a prior streak exists, otherwise rerun (W5-DES-05, U-P4-10).

## W3: monitored execution, delivery and settlement

`FollowUpSender` is defined in `noko-session::adapter` and consumed by `noko-runner`.

```rust
pub trait FollowUpSender: Send + Sync {
    async fn send_follow_up(&self, backend_session_id: &BackendSessionId, message: &str, cancel: CancellationToken) -> Result<(), AdapterError>;
}
pub async fn execute_monitored_step_attempt(context: AttemptContext) -> Result<NodeOutcome, RunnerError>;
pub async fn run_watchdog(context: WatchdogContext) -> Result<WatchdogOutcome, RunnerError>;
```

Activate for eligible Agent and Stdio attempts whenever enabled, even with neither deadline nor retry. Use injected `Clock::sleep`, `tokio::select!`, per-attempt child `CancellationToken` and structured tasks. Pass each `send_follow_up` a per-delivery child `CancellationToken`, cancelled on parent or attempt cancellation, supervisor step or attempt deadline expiry, or the delivery-only timeout `min(check_interval_seconds, nudge_grace_seconds)` driven by the injected `Clock`. Do not treat the delivery-only timeout as a run cancellation. On competing outcomes enforce parent cancellation > expired supervisor deadline > normal completion > watchdog claim; cancel and completely drain old attempt before starting a replacement (U-P4-04).

Settle recovery attempt durably as `ExecutionStatus::Failed`, `FailureKind::Stalled`, `keeps_session_running = true`, never Cancelled. Use canonical `stall_recovery:rerun:restart=<k>` or `stall_recovery:handover:restart=<k>:nudges=<n>` prefix; record replacement `input_snapshot.stallRecovery = { action, restartIndex, previousExecutionId }`. Reset nudges and charge exactly once per replacement. Emit flat `RunEvent` variants with snake_case type and camelCase fields:

| Variant | Type | Payload |
|---|---|---|
| `StallDetected` | `stall_detected` | `idleSeconds`, `consecutiveNudges`, `handoverRestarts` |
| `StallNudgeSent` | `stall_nudge_sent` | `nudgeIndex`, `nudgePrompt` |
| `StallRerunTriggered` | `stall_rerun_triggered` | `restartIndex` |
| `StallHandoverRestart` | `stall_handover_restart` | `handoverRestartIndex`, `previousExecutionId` |
| `StallExhausted` | `stall_exhausted` | `consecutiveNudges`, `handoverRestarts` |

## W4: crash resume and handover

```rust
pub fn reconstruct_charge(executions: &[StepExecution]) -> u32;
pub fn select_resume_action(executions: &[StepExecution]) -> ResumeAction;
pub trait WorkspaceSummaryProvider: Send + Sync {
    async fn summarize(&self, env: &RuntimeEnv, clock: &dyn Clock, cancel: &CancellationToken) -> Result<Option<String>, SummaryError>;
}
pub async fn build_stall_handover_prompt(prompts: &ComposedPrompts, context: &HandoverContext) -> Result<String, RunnerError>;
```

Count only canonical Failed/Stalled restart markers in the trailing non-imported execution slice; unaccepted running replacements do not add a charge. Resume priority: staged publication replay; pre-record settled handover/rerun marker; post-record unaccepted handover orphan linked to its settled predecessor; ordinary orphan. For both handover interruption boundaries recompose `ComposedPrompts` from step definition, variables and resolved input snapshot, retaining original objective and output contract (U-P4-01), reconstruct from persisted prior events/text and current workspace summary, force `SessionMode::New`, preserve linkage and exact charge across repeated crashes. Rerun uses original prompt. Never double-charge.

Synthesize handover from original prompt, up to 20 recent events and streamed text, and bounded workspace summary. Truncate text and summary to at most 8,192 bytes each on UTF-8 character boundaries, including multibyte tails (U-P4-03). Redact with `noko-redact` using injected `RuntimeEnv` and agent secrets. `WorkspaceSummaryProvider` uses injected clock, cancellation and configured environment paths for `git status --short` and `git diff --stat --no-ext-diff`; omit on timeout or non-git workspace, never hardcode PATH. Optional Rust-native template receives redacted `original_prompt`, `step_id`, `node_id`, `consecutive_nudges`, `handover_restart_index`, `previous_execution_id`, `recent_events`, `workspace_summary` and camelCase aliases.

## W5: test matrix

| Area | Required cases and assertions |
|---|---|
| Validation | all four layers and defaults; raw unknown/type failures and typed bounds even disabled; inherited `(5,10)` valid, `(60,45)` invalid, `(240,300)` valid, `(240,180)` invalid; request rejection before mutation |
| Pure decisions | exhaustive strategy, capability, streak, progress, threshold/grace and cap table; pre-threshold and pre-grace None even at cap; bounded nudges, deterministic fresh handover, shared cap and resume charge conservation |
| Fake clock | no-deadline/no-retry agent two nudges then fresh handover and completion; stdio rerun; disabled no-op; exact threshold/grace boundaries, timeout and cancellation races, joined children and no overlap |
| Delivery | success, transport error and delivery-only timeout with progress arriving during send or grace each reset without charge even at cap; no progress exercises each fallback; strict backend session binding; delayed/nonblocking fingerprint |
| Persistence | pre-record and post-record SQLite reopen, repeated interruption, staged publication priority, linkage and charge 1/1, recomposed original prompt and output contract, forced New, canonical nonterminal settlement and all five event payloads |
| Handover | CJK and other multibyte 8,192-byte boundaries, 20-event bound, secret and token redaction, missing git and bounded timeout, configured PATH and cancellation, template aliases |

## Formal traceability and verification

`formal/NokoSpec/Core/NodeStallWatchdog.lean` models decision order, delivery failure progress reset, bounded nudges, fresh-session synthesized handover, preservation before threshold/grace, shared cap and charge reconstruction. Compare Rust transition table against these proofs and run fake-clock and real SQLite reopen tests; formal proof alone cannot validate IO cancellation or redaction.

```sh
CARGO_TERM_QUIET=true cargo test -p noko-workflow stall
CARGO_TERM_QUIET=true cargo test -p noko-session stall
CARGO_TERM_QUIET=true cargo test -p noko-runner stall
CARGO_TERM_QUIET=true cargo clippy -p noko-runner --all-targets -- -D warnings
cd formal && lake env lean -DwarningAsError=true NokoSpec/Core/NodeStallWatchdog.lean
```

Run formatting checks and the runner E1 harness during Phase 4; use the repository's nextest quiet settings when invoking nextest.

## Completion criteria

- [ ] W1–W4 implemented with policy validation, bounded decisions, safe delivery and crash reconstruction.
- [ ] W5 fake-clock, persistence and prompt matrix passes; no leaked attempt tasks.
- [ ] Rust and Lean verification passes and modeled transition assumptions are reviewed.

## Progress Log

### 2026-11-28
Plan authored; implementation and execution of the test matrix remain for the Phase 4 coding wave.

### 2026-12-01
Connected eligible owner-bound direct GraphQL launches to atomic session and claim admission and Runner claim transfer. Focused GraphQL coverage exercises launch, SQLite reopen, waiter abort and stop, alongside existing synthetic resume coverage. A real launch-to-suspend-to-resume test remains blocked because the current Runner and GraphQL paths do not produce suspended sessions. The broader watchdog completion criteria remain open.

### 2026-12-01 — claimed suspension follow-up
Added combined claimed and suspendable runner entry points and a transaction-scoped SQLite claim release. A direct-driver regression now suspends a claimed run, reopens SQLite, checks ownership and contention, and resumes via GraphQL. The full execution launch suite still has three legacy synthetic positive fixtures failing with `SESSION_CONTROL_UNAVAILABLE`; their projection and sleep routes lack eligible claim and route history. Production Work composition remains open: it needs a runtime-gated claimed store preserving cancellation settlement, trusted launch authority, and claimed takeover admission. The broader completion criteria remain open.
