# IMPL-04A-CONT Wave 1: noko-session (Pure, SQLite-Free) Implementation Plan

**Plan ID**: `p4a-04-noko-session`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p4-session-store.md` (Tasks S1, S2, pure S5)
**Depends On**: None within `IMPL-04A-CONT` (consumes frozen `crates/core/noko-workflow` at HEAD `048f8cf`)
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§2 Rule 5, §5.1, §5.3); `design-docs/specs/design-node-stall-recovery.md` (§6, §9); `design-docs/specs/decisions.md` (`D12`, `D15`, `D18`, `D19`, `D20`, `D21`)

---

## 1. Intent, Context, and Ownership

Implement `crates/core/noko-session` as a **strictly pure, SQLite-free** crate containing session/execution/message models, pure store traits (`SessionStore`, `RuntimeTx`, `NestedInvocationStore`, `SnapshotLoader`) and in-memory `MemStore`, `_rielaInput` inbox resolution with `$rielaElidedKeys`/`$rielaSameAs` structural deduplication, runner-facing adapter/follow-up/plugin/event contracts (with object-safe `Pin<Box<dyn Future>>` async traits), 21-keyword JSON Schema output validator with pure-Rust UAX #29 grapheme-cluster counting and canonical bounded regex (fast `regex` + possessive-normalized bounded `fancy-regex`), and staged publication (`Publisher`).

`Cargo.toml` and `Cargo.lock` are already pre-scaffolded and frozen at HEAD `048f8cf`. Wave 2 sibling plans (`p4a-05-noko-store-sqlite` and `p4a-06-noko-loop`) depend directly on the public types and traits exported here. This worker edits ONLY `crates/core/noko-session/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/core/noko-session/src`, `crates/core/noko-session/tests`, `impl-plans/active/p4a-04-noko-session.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, or any other crate.
- Do NOT introduce `rusqlite`, `noko-sqlitex`, `noko-store-sqlite`, `noko-memory`, or any SQLite Cargo feature into `noko-session` (`D19`/`U-P4-08`).
- Do NOT route possessive-quantifier output-schema patterns through `noko-regexpx` (use workspace `regex`, `regex-syntax`, and `fancy-regex` directly per `design-workflow-runner.md` §2 Rule 5).
- Do NOT redefine `ReviewFinding`; re-export `noko_workflow::review_finding::ReviewFinding`.
- Do NOT use `unsafe`, `std::env` in `src/`, or `"gateway"` in user-facing diagnostics.
- Keep every `.rs` file (including tests) strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Object-safe `Pin<Box<dyn Future<Output = ...> + Send + '_>>` async traits (no `async-trait`): `crates/foundation/noko-clock/src/lib.rs:Clock`.
- Frozen workflow leaf types & plugin targets: `crates/core/noko-workflow/src/review_finding.rs:ReviewFinding`, `crates/core/noko-workflow/src/plugin.rs:AuthorizedPluginTarget`, `crates/core/noko-workflow/src/model/ids.rs:{WorkflowId, NodeId, StepId, TransitionLabel}`, `crates/core/noko-workflow/src/model/transition.rs:TransitionTarget`, `crates/core/noko-workflow/src/loop_evidence.rs:{GateResult, RecoveryLineage}`.
- Pinned no-follow file staging: `crates/foundation/noko-fsafe/src/root.rs:Root`.
- Advanced `fancy-regex` backtracking-limit reference cases: `crates/foundation/noko-regexpx/tests/behavior.rs:bounded_backtracking` (`^(a|aa)+\1b`, `backtrack_limit: 100`, `"a".repeat(30)`) and `crates/foundation/noko-regexpx/tests/behavior.rs:actual_fancy_backtracking_obeys_limit` (`^(a|aa)+(?=\1b)`, `backtrack_limit: 100`, `"a".repeat(30)`).
- Umbrella contract: `impl-plans/active/p4-session-store.md` (S1 & S2).

---

## 3. Deliverables and Contracts

All files under `crates/core/noko-session/src/` (split submodules so every file stays strictly `< 1000` lines; export modules `model`, `inbox`, `store`, `contracts`, `outputschema`, `publication` from `src/lib.rs` and re-export core public types at crate root for ergonomic Wave 2 consumption):

### 3.1 Models, Inbox, and Pure Store Seam (`model.rs`, `inbox.rs`, `store.rs`)

- Validated newtypes rejecting invalid values at construction:
  - `SessionId`: must match `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$` and reject `/` and `..`.
  - `ExecutionId`, `CommunicationId`, `BackendSessionId` (non-empty validated; reject control chars / whitespace-only).
- Algebraic status & error enums:
  - `SessionStatus::{Created, Running, Suspended, Completed, Failed, Cancelled}` with `is_terminal(&self) -> bool` (`Completed | Failed | Cancelled`).
  - `ExecutionStatus::{Running, Completed, Failed, Cancelled}`.
  - `FailureKind::{AdapterFailure, PolicyBlocked, NodeTimeout, PromptTooLarge, MaxStepsExceeded, BudgetExceeded, LoopNotConverging, Stalled, CrossWorkflowDispatchFailed, FanoutDispatchFailed, Cancelled, InvalidOutput, Unknown(String)}`.
  - `MessageLifecycleStatus::{Delivered, Consumed}`, `MessageDeliveryKind::{Direct, Broadcast, Fanout, CrossWorkflow}`.
  - `StoreError` (typed variants consumed and implemented by `noko-store-sqlite`: `NotFound`, `InvalidId`, `IncompatibleSchemaRequiresManualDiscard { path: PathBuf, stamped_generation: u32 }`, `DiscardRemovalFailed { path: PathBuf, partial: bool, source: std::io::Error }`, `OrphanSidecarsPresent { path: PathBuf }`, `CancellationPending`, `TerminalSnapshotConflict`, `FamilyDeletionBlocked { reason: String }`, `InvocationConflict`, `DigestMismatch`, `ConcurrentProbeMutation`, `FutureSchemaVersion { found: u32, max_supported: u32 }`, `InvalidLimit { field: &'static str, value: usize, min: usize, max: usize }`, `InvalidHistory(String)`, `Backend(String)`).
- Domain structs pinned for Wave 2 (`noko-store-sqlite` and `noko-loop`):
  - `StepExecution`: `execution_id: ExecutionId`, `step_id: StepId`, `node_id: NodeId`, `attempt: u32`, `status: ExecutionStatus`, `failure_kind: Option<FailureKind>`, `failure_reason: Option<String>`, `input_snapshot: serde_json::Value`, `accepted_output: Option<serde_json::Value>`, `output_digest: Option<String>`, `started_at: DateTime<Utc>`, `completed_at: Option<DateTime<Utc>>`, `tokens: i64`, `cost: i64`, `duration_ms: i64`, `backend: Option<String>`, `metadata: serde_json::Value`.
  - `WorkflowMessage`: `communication_id: CommunicationId`, `from_step_id: StepId`, `to_step_id: StepId`, `source_step_execution_id: ExecutionId`, `lifecycle_status: MessageLifecycleStatus`, `delivery_kind: MessageDeliveryKind`, `payload: serde_json::Value`, `created_order: u64`, `created_at: DateTime<Utc>`.
  - `SessionSnapshot` (with `pub type Snapshot = SessionSnapshot;`): `session_id: SessionId`, `root_session_id: SessionId`, `parent_session_id: Option<SessionId>`, `workflow_id: WorkflowId`, `status: SessionStatus`, `failure_kind: Option<FailureKind>`, `current_step_id: Option<StepId>`, `created_at: DateTime<Utc>`, `updated_at: DateTime<Utc>`, `executions: Vec<StepExecution>`, `messages: Vec<WorkflowMessage>`, `variables: serde_json::Value`, `recovery_lineage: Option<noko_workflow::loop_evidence::RecoveryLineage>`, `metadata: serde_json::Value`.
  - Nested invocation types: `NestedInvocationKind::{CrossWorkflow, DynamicWorkflow, Fanout}`, `NestedInvocationPhase::{Prepared, ChildTerminal, Delivered, RecoveryRequired}` (with `Ord` / precedence `RecoveryRequired > Delivered > ChildTerminal > Prepared`), `InvocationKey(String)`, `NestedReservation`, `NestedInvocation`.
  - Projection types: `ProjectionRequest`, `Projection`, `ProjectionDiagnostic`, `ProjectionError`, plus `pub use noko_workflow::review_finding::ReviewFinding;`.
- Pure store traits (implemented by `MemStore` here and by `SqliteStore` / `Tx<'_>` in `noko-store-sqlite`):
  - `SessionStore`: `load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>`, `save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError>`.
  - `RuntimeTx`: `save_snapshot_tx(&mut self, snap: &SessionSnapshot) -> Result<(), StoreError>`, `load_snapshot_tx(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>`, `delete_family_tx(&mut self, family_ids: &[SessionId]) -> Result<u64, StoreError>`.
  - `NestedInvocationStore`: `reserve(&self, request: &NestedReservation) -> Result<NestedInvocation, StoreError>`, `load(&self, key: &InvocationKey) -> Result<Option<NestedInvocation>, StoreError>`.
  - `SnapshotLoader`: `load_snapshot(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>`.
- `MemStore`: thread-safe (`RwLock`) in-memory implementation matching the exact observable semantics of `SessionStore`, `NestedInvocationStore`, and `SnapshotLoader` without SQLite.
- `inbox.rs`: `resolve_inbox(snapshot: &SessionSnapshot, step: &StepId) -> Result<serde_json::Value, InboxError>` resolving `_rielaInput` and deduplicating identical payloads via `$rielaElidedKeys` and `$rielaSameAs` JSON Pointer references; `SessionSnapshot::project(&self, request: &ProjectionRequest) -> Result<Projection, ProjectionError>` preserving projection diagnostics and extracting `ReviewFinding` lists.

### 3.2 Runner-Facing Contracts and Events (`contracts.rs`)

- Object-safe async traits returning `Pin<Box<dyn Future<Output = ...> + Send + 'a>>` (zero `async-trait` proc-macro dependency, matching `design-node-stall-recovery.md` §6 and `design-workflow-runner.md` §2 Rule 5):
  - `NodeAdapter::execute<'a>(&'a self, payload: &'a NodePayload) -> Pin<Box<dyn Future<Output = Result<NodeOutcome, AdapterError>> + Send + 'a>>`
  - `StdioNodeExecutor::execute_stdio<'a>(&'a self, payload: &'a NodePayload) -> Pin<Box<dyn Future<Output = Result<NodeOutcome, AdapterError>> + Send + 'a>>`
  - `FollowUpSender::send_follow_up<'a>(&'a self, backend_session_id: &'a BackendSessionId, message: &'a str, cancel: CancellationToken) -> Pin<Box<dyn Future<Output = Result<(), AdapterError>> + Send + 'a>>`
    - Helper/guard enforcing strict target binding: requires an observed non-empty `BackendSessionId`, never substitutes `ExecutionId`, and honors child `CancellationToken` on parent cancellation, supervisor deadline, and delivery-only timeout `min(check_interval_seconds, nudge_grace_seconds)`.
- Sync traits & contracts:
  - `PluginResolver::resolve(&self, target: &noko_workflow::plugin::AuthorizedPluginTarget) -> Result<PluginAction, PluginError>` (receives `AuthorizedPluginTarget` bound at preflight, never a raw name!).
  - `RunEndObserver`, `FinalizationAcknowledger`, `TerminalRecorder`, `AttachmentProjector`.
  - `PromptTemplate`, `NodePayload`, `ToolPolicy`, `ToolPolicyPreset`, `HandoverContract`, `SessionEnvelope`, `StepEnvelope`.
- `RunEvent` (9 core variants + 5 D18 stall variants) with flat `camelCase` wire payload keys and `snake_case` `"type"` tags:
  - `StallDetected { idle_seconds, consecutive_nudges, handover_restarts }` (`"stall_detected"`)
  - `StallNudgeSent { nudge_index, nudge_prompt }` (`"stall_nudge_sent"`)
  - `StallRerunTriggered { restart_index }` (`"stall_rerun_triggered"`)
  - `StallHandoverRestart { handover_restart_index, previous_execution_id }` (`"stall_handover_restart"`)
  - `StallExhausted { consecutive_nudges, handover_restarts }` (`"stall_exhausted"`)

### 3.3 Output Schema Validator, UAX #29 Graphemes, and Canonical Regex (`outputschema/{mod,schema,grapheme,regex_engine,extract}.rs`)

- `ValidationStatus::{Accepted, Rejected}`, `ValidatorOptions { pattern_match_timeout: Duration, backtrack_limit: usize }`, `OutputSchemaError::{InvalidSchema(String), PatternMatchTimeout { path: String, pattern: String }}`.
- `validate_output(schema, value, completion_passed, options) -> Result<ValidationStatus, OutputSchemaError>`:
  - Check `completion_passed` first; require top-level schema admitting JSON object.
  - Validate all 21 supported JSON Schema keywords (`type`, `properties`, `required`, `additionalProperties`, `items`, `minItems`, `maxItems`, `uniqueItems`, `enum`, `const`, `minLength`, `maxLength`, `pattern`, `minimum`, `maximum`, `exclusiveMinimum`, `exclusiveMaximum`, `multipleOf`, `anyOf`, `oneOf`, `allOf`), distinguishing strict integer vs float semantics.
  - `grapheme.rs`: pure-Rust UAX #29 extended grapheme-cluster counter (handling CRLF, Hangul, combining marks, Regional Indicator pairs, ZWJ emoji sequences) for `minLength`/`maxLength`.
  - `regex_engine.rs` (`W5-DES-06/08`, `U-P4-06`, `IMPL-04A-CONT-DES-04`, `IMPL-04A-CONT-DREV-03`):
    - One canonical Rust `regex-syntax`/`fancy-regex` Unicode dialect where without `(?s)` dot `.` matches `\r` and NOT `\n`.
    - Inspect AST with `regex_syntax::Parser`; route patterns with no advanced constructs (no lookaround, backreferences, atomic groups, possessive quantifiers — including plain `(a+)+b`) to linear-time `regex::Regex`. Fast-path matches execute without backtracking exhaustion and yield ordinary `ValidationStatus::Accepted`/`ValidationStatus::Rejected` verdicts **only when evaluation completes within `options.pattern_match_timeout`**.
    - Bounded syntax-aware parser normalizing possessive quantifiers (`X++`, `X*+`, `X?+`, `X{m,n}+`) into atomic equivalents (`(?>X+)`, etc.), respecting escapes, character classes `[...]`, and group boundaries `(...)`.
    - Enforce `options.pattern_match_timeout` uniformly across **both** engines (`regex` DFA fast path and bounded `fancy-regex`): exceeding `pattern_match_timeout` on either engine — even when the underlying match would have succeeded — OR exhausting `fancy_regex::RegexBuilder::backtrack_limit` (`RuntimeError::BacktrackLimitExceeded | RuntimeError::StackOverflow`) on bounded `fancy-regex` MUST return `Err(OutputSchemaError::PatternMatchTimeout { path, pattern })` carrying the field `path` and **original** `pattern` (NEVER `Accepted`, NEVER `Rejected`, NEVER publishes).
    - Keep an internal/crate-private timer seam (or `noko_clock::Clock` / elapsed-time helper) alongside live `Instant` checks so over-budget fast-path deadline exhaustion is tested deterministically without wall-clock flakiness.
  - `extract.rs`: candidate extraction in exact order: (1) complete trimmed JSON, (2) fenced code block preferring `json` tag, (3) string-aware balanced `{...}` object scanner.

### 3.4 Staged Publication (`publication.rs`)

- `Publisher`, `RoutingReconciler`, `RoutingDecider`, `PreCommitHook`, `Publication`, `PublicationError`.
- Exact pipeline ordering: `RoutingReconciler` -> branch evaluation -> `RoutingDecider` -> `StagePublication` (via pinned `noko_fsafe::Root` + `O_NOFOLLOW`) -> `PreCommitHook` -> `CommitPublication` or atomic `CommitNestedPublication`.
- Any pre-commit or validation error (including `PatternMatchTimeout`) aborts with zero publications committed.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT treat `OutputSchemaError::PatternMatchTimeout` as `ValidationStatus::Rejected` — it has NO verdict and MUST prevent publication.
  - Do NOT exempt linear-time `regex` DFA fast-path matches from `ValidatorOptions::pattern_match_timeout` (`IMPL-04A-CONT-DREV-03`): if elapsed match time exceeds the configured deadline on either engine (even for an otherwise-matching candidate), fail closed with `Err(OutputSchemaError::PatternMatchTimeout { path, pattern })` carrying the field path and original pattern, no verdict, and zero publication.
  - Do NOT route plain `(a+)+b` through `fancy-regex` to force a timeout (`IMPL-04A-CONT-DES-04`): plain `(a+)+b` has no advanced constructs, MUST stay on the linear-time `regex` DFA fast path (yielding ordinary `ValidationStatus::Rejected` on `"a".repeat(30) + "!"` when within budget), while backtracking-limit exhaustion is exercised with advanced `fancy-regex` patterns (`^(a|aa)+\1b` and `^(a|aa)+(?=\1b)`).
  - Do NOT naively regex-replace `++` inside character classes `[a++]` or escaped `\++` during possessive-to-atomic normalization; use a syntax-aware scanner.
  - Do NOT let `a.b` reject `a\rb` or match `a\nb` without dotall (`(?s)`).
  - Verify `RunEvent` wire JSON serializes `snake_case` `"type"` and `camelCase` payload fields matching `design-node-stall-recovery.md` §9.
- **Test cases (input -> expected)**:
  - Models & inbox: `SessionId` rejects empty, leading `-`/`.`, `..`, `/`, len `> 128`; accepts valid 1..=128 chars; `MemStore` parity; `_rielaInput` deduplicates identical nested payloads with `$rielaElidedKeys` / `$rielaSameAs`; `ReviewFinding` extraction and projection diagnostics.
  - Contracts & events: `FollowUpSender` rejects empty `BackendSessionId` and propagates child `CancellationToken` cancellation; `PluginResolver` binds `AuthorizedPluginTarget`; all 5 D18 stall `RunEvent` variants serialize with exact wire keys (`idleSeconds`, `consecutiveNudges`, `handoverRestarts`, `nudgeIndex`, `nudgePrompt`, `restartIndex`, `handoverRestartIndex`, `previousExecutionId`).
  - Output schema: all 21 JSON Schema keywords, `completion_passed == false` gate, top-level non-object schema rejected, grapheme-cluster length (`e\u{0301}` = 1, flag pair = 1, ZWJ sequence = 1), integer vs float (`1.0` vs `1.5`), `anyOf`/`oneOf`/`allOf`, `uniqueItems`.
  - Canonical regex vectors (`p4-session-store.md` matrix, `IMPL-04A-CONT-DES-04`, `IMPL-04A-CONT-DREV-03`): `a.b` matches `"a\rb"` and rejects `"a\nb"`; `a{1,2}+a` matches `"aaa"`, rejects `"aa"`; `a++b` matches `"aaab"`; `a*+a` rejects `"aaa"`; `a?+a` matches `"aa"`, rejects `"a"`; `(?>a+)b` matches `"aaab"`, `(?>a+)a` rejects `"aaa"`; escaped `\++` and class `[a++]` unaffected by normalization; differential tests confirm fast `regex` and bounded `fancy-regex` agree on eligible subset within budget; plus all three distinct budget/fast-path regression traces:
    1. *In-budget plain fast-path control*: plain `(a+)+b` on `"a".repeat(30) + "!"` within budget stays on the linear-time `regex` DFA fast path and returns ordinary `Ok(ValidationStatus::Rejected)` (NOT `PatternMatchTimeout`).
    2. *Advanced `fancy-regex` backtrack-limit exhaustion*: `^(a|aa)+\1b` and `^(a|aa)+(?=\1b)` on `"a".repeat(30)` with `backtrack_limit: 100` (matching `crates/foundation/noko-regexpx/tests/behavior.rs:46,111`) return `Err(OutputSchemaError::PatternMatchTimeout { path, pattern })` with field `path` and original `pattern`, no verdict, and zero publication.
    3. *Over-budget fast-path wall-clock deadline exhaustion*: a fast-path-eligible pattern (such as plain `(a+)+b` on a matching candidate `"a...ab"`) whose elapsed match time exceeds a small nonzero `pattern_match_timeout` fails closed with `Err(OutputSchemaError::PatternMatchTimeout { path, pattern })` carrying the field `path` and original `pattern`, no verdict, and zero publication (never returning `Accepted`).
  - Candidate extraction & publication: complete JSON > json fence > generic fence > balanced object scanner; strict ordering (`Reconciler -> Decider -> Stage -> PreCommitHook -> Commit`) and rollback on hook error or `PatternMatchTimeout` (both advanced backtrack exhaustion and over-budget fast-path deadline exhaustion) with zero committed messages.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-session --lib --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-session -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-session --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-session --locked`
- `CARGO_TERM_QUIET=true cargo tree -p noko-session -e normal --locked` -> confirms zero `rusqlite`, `noko-sqlitex`, `noko-memory`, or `noko-store-sqlite` dependencies.

### Completion Criteria

- [x] Pure `noko-session` models, inbox, `MemStore`, contracts, `RunEvent`, 21-keyword + canonical regex `outputschema`, and staged `publication` implemented
- [x] Zero SQLite dependencies or features in `crates/core/noko-session`
- [x] All regex, grapheme, inbox, contract, and publication test cases pass, including all three distinct `IMPL-04A-CONT-DES-04` / `IMPL-04A-CONT-DREV-03` traces (in-budget plain `(a+)+b` rejection, advanced `^(a|aa)+\1b`/`^(a|aa)+(?=\1b)` backtrack exhaustion, and over-budget fast-path deadline exhaustion with zero publication)
- [x] Every `.rs` file is strictly `< 1000` lines, `unsafe_code = "forbid"`, zero `std::env`, zero `"gateway"` in diagnostics
- [x] All scoped verification commands pass with exit code `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-workflow-runner.md` (§2 Rule 5, §5.1, §5.3), `design-node-stall-recovery.md` (§6, §9), and `p4-session-store.md` (S1–S2).
- Pending Wave 3 execution after `p4a-02-noko-workflow`.

### Session: 2026-11-29 (IMPL-04A-CONT Step 4 Plan Alignment)
- Aligned plan as `IMPL-04A-CONT` Wave 1 (`dependsOn: []`) consuming frozen `crates/core/noko-workflow` at HEAD `048f8cf`.
- Updated `noko_workflow::plugin::AuthorizedPluginTarget` reference to `crates/core/noko-workflow/src/plugin.rs`, aligned `FollowUpSender` boxed-future contract with `design-node-stall-recovery.md` §6 (`IMPL-04A-CONT-DES-02`), and pinned cross-crate `SessionSnapshot`/`StepExecution`/`WorkflowMessage`/`StoreError` fields consumed by parallel Wave 2 (`p4a-05-noko-store-sqlite` and `p4a-06-noko-loop`).

### Session: 2026-11-29 (IMPL-04A-CONT Step 4 Backtracking & Deadline Alignment)
- Reconciled prior abandoned partial-implementation note (HEAD `34468d0` retains stub `crates/core/noko-session/src/lib.rs`; full Wave 1 implementation starts cleanly from stub).
- Applied accepted `IMPL-04A-CONT-DES-04` and Step 3 `IMPL-04A-CONT-DREV-03`: replaced the stale plain `(a+)+b` timeout expectation with the three distinct regression traces (in-budget plain `(a+)+b` fast-path `Rejected`, advanced `^(a|aa)+\1b` / `^(a|aa)+(?=\1b)` backtrack-limit `PatternMatchTimeout`, and over-budget fast-path `pattern_match_timeout` failing closed with field `path`, original `pattern`, no verdict, and zero publication).

### Session: 2026-11-29 (IMPL-04A-CONT Step 6 Partial Implementation)
- Added validated session and execution identifiers, core session/execution/message models, storage error and snapshot seams, a basic in-memory snapshot store, runner adapter/follow-up/plugin interfaces, and stall event wire variants.
- Added an initial nested reservation store, inbox and projection, follow-up timing helper, schema validator and bounded regex engine, grapheme counter, candidate extraction, and staged publication hooks. Added focused tests for models, contracts, schema keywords, regex paths and publication failures.
- In-progress isolated tests passed 20/20 before the latest follow-up test edit. A standalone Unicode 16 extended-grapheme corpus check passed 1,093/1,093 cases; see the plan-local evidence logs. These are not final verification.
- Implementation remains incomplete pending final-source behavioral verification, a bounded review of parser and cross-crate contract details, and required scoped final checks. No completion criterion has been marked complete. Independent review follows in later workflow steps.
- Addressed author self-check findings by revalidating routed output, preserving fixed-width regex escapes, comparing integer bounds and divisibility exactly, and protecting reserved inbox keys and marker payloads. Replaced a timing-sensitive publication regression with a test-only deterministic elapsed-time seam.
- Source-matched isolated `cargo test -p noko-session --locked` passed 23 tests and isolated scoped Clippy passed; complete logs are in the plan-local evidence directory. Final required scoped gates and independent review remain downstream; completion criteria remain unchecked pending the required gates.

### Session: 2026-11-29 (IMPL-04A-CONT Step 6 Verification)
- Corrected decimal `multipleOf` to use exact coefficient/exponent divisibility and added the explicit atomic-group, generic-fence, and both advanced backtracking publication regressions.
- Final-source scoped check, format, Clippy, nextest, and dependency-tree commands exited `0`; nextest ran 24 tests with 24 passed and zero failures. Complete logs: `tmp/impl-04a-cont-session-store-loop/p4a-04-noko-session/agent-stable3-{check,fmt,clippy,nextest,tree}.log`.
- Dependency inspection found no SQLite dependency in the normal tree. All session Rust files are below 1,000 lines, the crate forbids unsafe code, and source inspection found no `std::env` or prohibited diagnostic term.
- The implementation-phase criteria are satisfied; independent integrity, adversarial, and integration review and workflow finalization remain subsequent steps.

### Session: 2026-11-29 (P4A-04-REGEX-01 Review Revision)
- Corrected possessive normalization for class-leading `]`, nested classes, valid counted repetitions versus literal braces, extended-mode comments and Unicode whitespace, chained quantifier rejection, and short Unicode-property escapes. Added matcher, schema and fast/bounded differential regressions while preserving the original timeout and possessive cases.
- Current-source scoped check, format, Clippy, nextest and dependency-tree gates each exited `0`; nextest passed 27/27 tests. Complete logs:
  - `tmp/impl-04a-cont-session-store-loop/p4a-04-noko-session/regex-review-stable4-check.log`
  - `tmp/impl-04a-cont-session-store-loop/p4a-04-noko-session/regex-review-stable4-fmt.log`
  - `tmp/impl-04a-cont-session-store-loop/p4a-04-noko-session/regex-review-stable4-clippy.log`
  - `tmp/impl-04a-cont-session-store-loop/p4a-04-noko-session/regex-review-stable4-nextest.log`
  - `tmp/impl-04a-cont-session-store-loop/p4a-04-noko-session/regex-review-stable4-tree.log`
- Independent re-review and workflow finalization remain subsequent steps.
