# Phase 4 Session and SQLite Store Implementation Plan

**Status**: Ready  
**Design Reference**: [Workflow runner §§2, 5, 11–13](../../design-docs/specs/design-workflow-runner.md), [decisions D15, D19–D21](../../design-docs/specs/decisions.md)  
**Created / Last Updated**: 2026-11-28

## Scope and dependencies

Implement pure `noko-session` models, contracts, validation and publication, and separate `noko-store-sqlite` persistence. SQLite must not be a Cargo feature of the session crate: feature unification must not introduce persistence or bot dependencies into runner builds (D19, U-P4-08). Workflow types and authorized plugin bindings are dependencies; nested runner and specialist integration belong to their own plans. See `formal/NokoSpec/Core/SessionStore.lean` for relational proof obligations. Rust implementation and workspace wiring occur only in Phase 4 after D17 review.

## Tasks and deliverables

| Task | Deliverable | Dependency | Status |
|---|---|---|---|
| S1 | `crates/noko-session/src/{model,inbox,store}.rs` | workflow models | NOT_STARTED |
| S2 | `crates/noko-session/src/{contracts,outputschema,publication}.rs` | S1, authorized plugin binding | NOT_STARTED |
| S3 | `crates/noko-store-sqlite/src/{schema,session}.rs` | S1 | NOT_STARTED |
| S4 | `crates/noko-store-sqlite/src/{journal,auxiliary}.rs` | S3 | NOT_STARTED |
| S5 | integration and invariant tests for both crates | S1–S4 | NOT_STARTED |

Modules may contain private submodules as necessary; the eight paths above denote ownership groups, not a requirement for oversized files.

### S1: models, inbox, and pure store seam

```rust
pub struct SessionId(String);
pub struct ExecutionId(String);
pub struct CommunicationId(String);
pub struct BackendSessionId(String);
pub enum SessionStatus { Created, Running, Suspended, Completed, Failed, Cancelled }
pub enum ExecutionStatus { Running, Completed, Failed, Cancelled }
pub enum FailureKind { AdapterFailure, PolicyBlocked, NodeTimeout, PromptTooLarge, MaxStepsExceeded, BudgetExceeded, LoopNotConverging, Stalled, CrossWorkflowDispatchFailed, FanoutDispatchFailed, Cancelled, InvalidOutput, Unknown(String) }
pub enum MessageLifecycleStatus { Delivered, Consumed }
pub enum MessageDeliveryKind { Direct, Broadcast, Fanout, CrossWorkflow }
pub trait SessionStore: Send + Sync {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>;
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError>;
}
pub trait RuntimeTx {
    fn save_snapshot_tx(&mut self, snap: &SessionSnapshot) -> Result<(), StoreError>;
    fn load_snapshot_tx(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>;
    fn delete_family_tx(&mut self, family_ids: &[SessionId]) -> Result<u64, StoreError>;
}
pub trait NestedInvocationStore: Send + Sync {
    fn reserve(&self, request: &NestedReservation) -> Result<NestedInvocation, StoreError>;
    fn load(&self, key: &InvocationKey) -> Result<Option<NestedInvocation>, StoreError>;
}
pub trait SnapshotLoader { fn load_snapshot(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>; }
pub struct MemStore;
pub use noko_workflow::review_finding::ReviewFinding;
impl Snapshot { pub fn project(&self, request: &ProjectionRequest) -> Result<Projection, ProjectionError>; }
pub fn resolve_inbox(snapshot: &Snapshot, step: &StepId) -> Result<serde_json::Value, InboxError>;
```

Validate `SessionId` against `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$` and reject `..`; validate other IDs at construction. Terminal session states are Completed, Failed, Cancelled. Resolve `_rielaInput` and structural duplicate payloads via `$rielaElidedKeys` and `$rielaSameAs`; extract review findings using the canonical noko-workflow leaf type without redefining it, and preserve projection diagnostics. `MemStore` implements the same observable contracts without SQLite.

### S2: contracts, schema and publication

```rust
pub trait NodeAdapter: Send + Sync { async fn execute(&self, payload: &NodePayload) -> Result<NodeOutcome, AdapterError>; }
pub trait StdioNodeExecutor: Send + Sync { async fn execute_stdio(&self, payload: &NodePayload) -> Result<NodeOutcome, AdapterError>; }
pub trait FollowUpSender: Send + Sync { async fn send_follow_up(&self, backend_session_id: &BackendSessionId, message: &str, cancel: CancellationToken) -> Result<(), AdapterError>; }
pub trait RunEndObserver: Send + Sync { fn on_end(&self, event: &RunEvent); }
pub trait PluginResolver: Send + Sync { fn resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError>; }
pub trait FinalizationAcknowledger { fn acknowledge(&self, evidence: &FinalizationEvidence) -> Result<(), PublicationError>; }
pub trait TerminalRecorder { fn record_terminal(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError>; }
pub trait AttachmentProjector { fn project(&self, attachment: &Attachment) -> Result<ProjectedAttachment, ProjectionError>; }
pub struct PromptTemplate { pub template: String }
pub struct NodePayload { pub input: serde_json::Value, pub tool_policy: ToolPolicy }
pub struct ToolPolicy { pub preset: ToolPolicyPreset }
pub struct HandoverContract { pub prompt: String }
pub enum RunEvent { SessionStarted, StepStarted, BackendEvent, SilenceWarning, Handover, LoopStall, BudgetExceeded, StepCompleted, SessionCompleted, StallDetected, StallNudgeSent, StallRerunTriggered, StallHandoverRestart, StallExhausted }
pub enum ValidationStatus { Accepted, Rejected }
pub struct ValidatorOptions { pub pattern_match_timeout: Duration, pub backtrack_limit: usize }
pub enum OutputSchemaError { InvalidSchema(String), PatternMatchTimeout { path: String, pattern: String } }
pub fn validate_output(schema: &serde_json::Value, value: &serde_json::Value, completion_passed: bool, options: &ValidatorOptions) -> Result<ValidationStatus, OutputSchemaError>;
pub trait Publisher { fn publish(&self, candidate: &Candidate) -> Result<Publication, PublicationError>; }
```

Attach typed session and step envelopes and event-specific payloads. Wire types are snake_case and payload keys camelCase. StallDetected carries idleSeconds, consecutiveNudges, handoverRestarts; StallNudgeSent carries nudgeIndex, nudgePrompt; StallRerunTriggered carries restartIndex; StallHandoverRestart carries handoverRestartIndex, previousExecutionId; StallExhausted carries consecutiveNudges, handoverRestarts. Follow-up requires an observed non-empty BackendSessionId and never substitutes ExecutionId. Honor the child CancellationToken on parent cancellation, supervisor deadline and the delivery-only timeout `min(check_interval_seconds, nudge_grace_seconds)`; without an observed ID, no nudge is sent. Bind a unique enabled manifest action before dispatch: `PluginResolver` receives `AuthorizedPluginTarget`, not a node-selected registry name (D20). Provide tool-policy presets, prompt rendering, attachment projection, handover and optional finalization/terminal seams.

Check `completion_passed` first; validate the 21 supported JSON Schema keywords and require a top-level schema admitting object. Apply grapheme-cluster lengths, integer/float semantics, `anyOf`, `oneOf`, `allOf`, and `uniqueItems`. Extract candidates in order: complete trimmed JSON, fenced block preferring json, then string-aware balanced object scanner. Stage files via pinned root and `O_NOFOLLOW`. Publish only through `RoutingReconciler` → branch evaluation → `RoutingDecider` → `StagePublication` → `PreCommitHook` → `CommitPublication` or atomic `CommitNestedPublication`.

W5-DES-06/08: use one canonical Rust regex-syntax/fancy-regex Unicode dialect. Without dotall, dot matches carriage return but not newline. Use linear-time `regex` only for patterns without advanced constructs; prove equivalent verdicts against bounded fallback for its eligible subset. Advanced atomic groups, lookaround, backreferences and Unicode properties use bounded fancy-regex with nonzero timeout and step budget. Normalize possessive `X++`, `X*+`, `X?+`, `X{m,n}+` into atomic equivalents using a bounded syntax-aware parser respecting escapes, classes and group boundaries. Distinguish invalid syntax, ordinary `ValidationStatus::Rejected`, and `Err(OutputSchemaError::PatternMatchTimeout { path, .. })`: timeout has no verdict and must never publish.

### S3: schema and relational session store

```rust
pub struct SqliteStore;
pub struct Tx<'a> { /* borrows caller transaction */ }
pub struct ExclusiveRootAuthority { /* attested OS-enforced exclusive mutation boundary */ }
pub enum DiscardOutcome { NoOp, Discarded }
pub enum StoreError { IncompatibleSchemaRequiresManualDiscard { path: PathBuf, stamped_generation: u32 }, DiscardRemovalFailed { path: PathBuf, partial: bool, source: std::io::Error }, OrphanSidecarsPresent { path: PathBuf }, CancellationPending, TerminalSnapshotConflict /* other typed errors */ }
pub fn has_complete_path(stamped: u32, target: u32, sources: &[u32]) -> bool;
pub fn decide_discard(probe: &SchemaProbe) -> bool;
pub fn decide_terminal_write(input: &TerminalWriteInput) -> Result<(), StoreError>;
pub fn decide_family_deletion(input: &FamilyDeletionInput) -> Result<(), StoreError>;
```

Use `<root>/runtime-message-log.sqlite`, generation 13, and a shared caller `Tx<'_>`; never nest BEGIN, COMMIT or ROLLBACK inside a supplied transaction. Writable opens use `.noko/runtime-schema.lock` with existing `.vemna`/`.riela` fallback; read-only locks only absent/empty DB and strict read-only never locks. Cache identity `(dev, ino, schema_version, user_version)` and JSONB availability. Sources `{2,3,9,10,11,12}` must form the whole chain: 9–12 migrate, 0–8 including 2 and 3 have no path, empty unstamped DB is fresh, and newer generation errors. Discard eligibility requires writable, older no-path generation, absent/empty definition heads and a qualifying legacy table; unreadable, newer, migratable and read-only stores never discard.

W5-DES-03/07: `ExclusiveRootAuthority` requires attested OS-enforced isolation against independent directory writers, absent by default; advisory locks and owner mode cannot establish it. Without authority, return `IncompatibleSchemaRequiresManualDiscard` with zero removals. Under authority hold schema lock and EUID-owned `PinnedRoot` with `(mode & 0o022) == 0`; open DB `O_NOFOLLOW`, verify regular, EUID-owned, single-link, hold exclusive nonblocking `flock`, and recheck `same_file`. Independently verify each present sidecar similarly, including identity; any failed precheck causes zero removals. Unlink main DB first and check every `unlinkat`. Main unlink failure returns `DiscardRemovalFailed { partial: false }` with DB and committed WAL intact; sidecar failure returns `partial: true`, invalidates cache and closes DB, without success or fresh creation. Only verified zero DB/WAL/SHM entries permit `Discarded`, warning and `GenerationFresh`. On reopen with missing main and orphan sidecars, return `OrphanSidecarsPresent` without authority; with authority and lock verify and remove all orphans, check errors, and allow fresh only after zero entries. Never unlink sidecars blindly.

`decide_terminal_write` applies only to a session bound to a work attempt. Pending cancellation gates incoming terminal writes only, except cancellation settlement or `Failed(Stalled)` under pending handover. A stored terminal snapshot rejects nonterminal, different status/failure kind, and stale timestamp; only same terminal pair with nondecreasing timestamp is accepted. No-attempt sessions bypass this guard.

Store header `_rielaExecutionStorage: "rows"`, canonical witness and count, ordinal execution rows, `(root_session_id, sha256)` payloads and fragment edges. Delta save requires cached IDs as prefix and matching witness. Release only payloads with no execution, nested invocation or payload references; recursively sweep orphan edges and newly unreferenced payloads to termination. `delete_family_tx` refuses running, pinned or externally referenced sessions, atomically deletes approved family rows and sweeps payloads, preserving external families bit-for-bit.

### S4: journal and auxiliary stores

Invocation keys are SHA-256 of big-endian u64 length-prefixed `(parent_session_id, source_step_execution_id, branch_id)`; fanout receipt uses `fanout-join`, communication ID is `nested-<first 32 hex>`. Phase precedence is RecoveryRequired > Delivered > ChildTerminal > Prepared. Identical reservations replay idempotently, divergent reservations conflict; publish parent messages at most once, fence child execution after recovery, and refuse a fence after delivery. Hydrate immutable reservation, terminal and callee references only after digest verification. Definition bundles use `HistoryEngine`, pins and retention; startup identities use triggers for O(1) cold reads. Bound web summaries to 1..=200 and messages to 1..=500.

## Test matrix and pitfalls

| Area | Required cases and expected result |
|---|---|
| Models/inbox | ID bounds, invalid paths and `..`; lifecycle transitions; duplicate nested JSON and elision references; projection diagnostics and finding extraction; MemStore contract parity; follow-up requires observed non-empty BackendSessionId, never ExecutionId, and propagates child cancellation on parent cancellation, supervisor deadline and delivery timeout. |
| Schema/discard | Every generation 0–14; legacy tables, nonempty heads, unreadable/read-only; absent authority gives zero removals; symlink, hardlink, foreign owner, drift and failed lock give zero removals; main unlink failure preserves DB and committed WAL; each sidecar unlink failure returns partial true; interruption and orphan reopen cannot create fresh until verified cleanup; successful clean removal. |
| Terminal | No attempt bypass; pending cancellation permits nonterminal but rejects ordinary terminal; both settlement exceptions; terminal to running, changed pair, stale rewrite rejected; identical nonstale rewrite accepted. |
| Payload/family | Prefix and witness mismatch force safe save; shared fragments and nested references survive recursive sweep; unreferenced chains terminate; running/pinned/external reference veto and external family byte equality; transaction rollback. |
| Journal | Deterministic key boundaries, replay versus conflict, phase ordering, delivery exactly once, fence timing, digest corruption and hydration, rollback. |
| Output | All 21 keywords, object preflight, grapheme clusters, number semantics, combinators and uniqueness; candidate extraction and publication ordering/rollback; malformed pattern versus non-match versus timeout with zero publication. |
| Regex | `a.b` matches `a\rb` and rejects `a\nb`; `a{1,2}+a` matches `aaa`, rejects `aa`; `a++b` matches `aaab`; `a*+a` rejects `aaa`; `a?+a` matches `aa`, rejects `a`; `(?>a+)b` matches `aaab`, `(?>a+)a` rejects `aaa`; catastrophic backtracking yields PatternMatchTimeout and no verdict. Differential fast/fallback tests cover flags, anchors, Unicode and escaped/class/group quantifiers. |
| Auxiliary | Definition pin/retention, trigger projections and both inclusive web limits and out-of-range rejection. |

## Phase 4 verification

Run after implementation, with isolated output where appropriate:

```sh
CARGO_TERM_QUIET=true cargo test -p noko-session -p noko-store-sqlite
CARGO_TERM_QUIET=true cargo clippy -p noko-session -p noko-store-sqlite --all-targets -- -D warnings
CARGO_TERM_QUIET=true cargo tree -p noko-runner
cd formal && lake build
```

Inspect the runner dependency tree in standalone and combined workspace builds for absence of SQLite and bot crates; use the workspace's actual combined build invocation once wired. Verify Lean `SessionStore.lean` proofs against the implementation contracts; full serial Lean wiring belongs to the downstream formal plan.

## Completion criteria

- [ ] S1–S4 implemented with isolated crates and caller transactions.
- [ ] Test matrix and Phase 4 verification pass, including failure-injection and engine agreement.
- [ ] Lean relational obligations and dependency isolation traced and reviewed.

## Progress Log

### 2026-11-28
Plan authored; Phase 4 implementation has not started.
