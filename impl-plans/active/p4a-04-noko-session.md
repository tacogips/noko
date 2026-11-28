# IMPL-04A Wave 3: noko-session (Pure, SQLite-Free) Implementation Plan

**Plan ID**: `p4a-04-noko-session`
**Status**: Ready
**Parent Umbrella**: `impl-plans/active/p4-session-store.md` (Tasks S1, S2, pure S5)
**Depends On**: `p4a-02-noko-workflow`
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§2 Rule 5, §5.1, §5.3); `design-docs/specs/design-node-stall-recovery.md` (§6, §9); `design-docs/specs/decisions.md` (`D12`, `D15`, `D18`, `D19`, `D20`, `D21`)

---

## 1. Intent, Context, and Ownership

Implement `crates/core/noko-session` as a **strictly pure, SQLite-free** crate containing session/execution/message models, pure store traits (`SessionStore`, `RuntimeTx`, `NestedInvocationStore`, `SnapshotLoader`) and in-memory `MemStore`, `_rielaInput` inbox resolution with `$rielaElidedKeys`/`$rielaSameAs` structural deduplication, runner-facing adapter/follow-up/plugin/event contracts (with object-safe `Pin<Box<dyn Future>>` async traits), 21-keyword JSON Schema output validator with pure-Rust UAX #29 grapheme-cluster counting and canonical bounded regex (fast `regex` + possessive-normalized bounded `fancy-regex`), and staged publication (`Publisher`).

`Cargo.toml` and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p4a-01-workspace-scaffolds-sqlitex`). This worker edits ONLY `crates/core/noko-session/{src,tests}` and its own Progress Log.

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

- Object-safe `Pin<Box<dyn Future<Output = ...> + Send + '_>>` async traits (no `async-trait`): `crates/foundation/noko-clock/src/lib.rs:12-17`.
- Leaf workflow types & plugin targets: `crates/core/noko-workflow/src/{review_finding.rs,validate/plugin.rs}`.
- Pinned no-follow file staging: `crates/foundation/noko-fsafe/src/root.rs`.
- Umbrella contract: `impl-plans/active/p4-session-store.md` (S1 & S2).

---

## 3. Deliverables and Contracts

All files under `crates/core/noko-session/src/` (split submodules so every file stays strictly `< 1000` lines):

### 3.1 Models, Inbox, and Pure Store Seam (`model.rs`, `inbox.rs`, `store.rs`)

- Validated newtypes rejecting invalid values at construction:
  - `SessionId`: must match `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$` and reject `/` and `..`.
  - `ExecutionId`, `CommunicationId`, `BackendSessionId` (non-empty validated).
- Algebraic status & error enums:
  - `SessionStatus::{Created, Running, Suspended, Completed, Failed, Cancelled}` with `is_terminal(&self) -> bool` (`Completed | Failed | Cancelled`).
  - `ExecutionStatus::{Running, Completed, Failed, Cancelled}`.
  - `FailureKind::{AdapterFailure, PolicyBlocked, NodeTimeout, PromptTooLarge, MaxStepsExceeded, BudgetExceeded, LoopNotConverging, Stalled, CrossWorkflowDispatchFailed, FanoutDispatchFailed, Cancelled, InvalidOutput, Unknown(String)}`.
  - `MessageLifecycleStatus::{Delivered, Consumed}`, `MessageDeliveryKind::{Direct, Broadcast, Fanout, CrossWorkflow}`.
  - `StoreError` (typed variants consumed and implemented by `noko-store-sqlite`: `NotFound`, `InvalidId`, `IncompatibleSchemaRequiresManualDiscard { path, stamped_generation }`, `DiscardRemovalFailed { path, partial, source }`, `OrphanSidecarsPresent { path }`, `CancellationPending`, `TerminalSnapshotConflict`, `FamilyDeletionBlocked { reason }`, `InvocationConflict`, `DigestMismatch`, `ConcurrentProbeMutation`, `FutureSchemaVersion`, `Backend(String)`, etc.).
- Domain structs (`SessionSnapshot`, `StepExecution`, `WorkflowMessage`, `NestedReservation`, `NestedInvocation`, `InvocationKey`, `ProjectionRequest`, `Projection`) and `pub use noko_workflow::review_finding::ReviewFinding;`.
- Pure store traits (implemented by `MemStore` here and by `SqliteStore` in `noko-store-sqlite`):
  - `SessionStore`: `load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError>`, `save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError>`.
  - `RuntimeTx`: `save_snapshot_tx`, `load_snapshot_tx`, `delete_family_tx`.
  - `NestedInvocationStore`: `reserve`, `load`.
  - `SnapshotLoader`: `load_snapshot`.
- `MemStore`: thread-safe (`RwLock`) in-memory implementation matching the exact observable semantics of `SessionStore`, `NestedInvocationStore`, and `SnapshotLoader` without SQLite.
- `inbox.rs`: `resolve_inbox(snapshot, step) -> Result<serde_json::Value, InboxError>` resolving `_rielaInput` and deduplicating identical payloads via `$rielaElidedKeys` and `$rielaSameAs` JSON Pointer references; `Snapshot::project` preserving projection diagnostics and extracting `ReviewFinding` lists.

### 3.2 Runner-Facing Contracts and Events (`contracts.rs`)

- Object-safe async traits returning `Pin<Box<dyn Future<Output = ...> + Send + '_>>`:
  - `NodeAdapter::execute(&self, payload: &NodePayload) -> Pin<Box<dyn Future<Output = Result<NodeOutcome, AdapterError>> + Send + '_>>`
  - `StdioNodeExecutor::execute_stdio(&self, payload: &NodePayload) -> Pin<Box<dyn Future<Output = Result<NodeOutcome, AdapterError>> + Send + '_>>`
  - `FollowUpSender::send_follow_up(&self, backend_session_id: &BackendSessionId, message: &str, cancel: CancellationToken) -> Pin<Box<dyn Future<Output = Result<(), AdapterError>> + Send + '_>>`
    - Helper/guard enforcing strict target binding: requires an observed non-empty `BackendSessionId`, never substitutes `ExecutionId`, and honors child `CancellationToken` on parent cancellation, supervisor deadline, and delivery-only timeout `min(check_interval_seconds, nudge_grace_seconds)`.
- Sync traits & contracts:
  - `PluginResolver::resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError>` (receives `AuthorizedPluginTarget` bound at preflight, never a raw name!).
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
  - `regex_engine.rs` (`W5-DES-06/08`, `U-P4-06`):
    - One canonical Rust `regex-syntax`/`fancy-regex` Unicode dialect where without `(?s)` dot `.` matches `\r` and NOT `\n`.
    - Inspect AST with `regex_syntax::Parser`; route patterns with no advanced constructs (no lookaround, backreferences, atomic groups, possessive quantifiers) to linear-time `regex::Regex`.
    - Bounded syntax-aware parser normalizing possessive quantifiers (`X++`, `X*+`, `X?+`, `X{m,n}+`) into atomic equivalents (`(?>X+)`, etc.), respecting escapes, character classes `[...]`, and group boundaries `(...)`.
    - Evaluate advanced patterns with bounded `fancy_regex::RegexBuilder` enforcing nonzero `backtrack_limit` and `pattern_match_timeout`; map timeouts/backtrack exhaustion to `Err(OutputSchemaError::PatternMatchTimeout { path, pattern })` (NEVER `Rejected`, NEVER publishes).
  - `extract.rs`: candidate extraction in exact order: (1) complete trimmed JSON, (2) fenced code block preferring `json` tag, (3) string-aware balanced `{...}` object scanner.

### 3.4 Staged Publication (`publication.rs`)

- `Publisher`, `RoutingReconciler`, `RoutingDecider`, `PreCommitHook`, `Publication`, `PublicationError`.
- Exact pipeline ordering: `RoutingReconciler` -> branch evaluation -> `RoutingDecider` -> `StagePublication` (via pinned `noko_fsafe::Root` + `O_NOFOLLOW`) -> `PreCommitHook` -> `CommitPublication` or atomic `CommitNestedPublication`.
- Any pre-commit or validation error (including `PatternMatchTimeout`) aborts with zero publications committed.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT treat `OutputSchemaError::PatternMatchTimeout` as `ValidationStatus::Rejected` — it has NO verdict and MUST prevent publication.
  - Do NOT naively regex-replace `++` inside character classes `[a++]` or escaped `\++` during possessive-to-atomic normalization; use a syntax-aware scanner.
  - Do NOT let `a.b` reject `a\rb` or match `a\nb` without dotall (`(?s)`).
  - Verify `RunEvent` wire JSON serializes `snake_case` `"type"` and `camelCase` payload fields matching `design-node-stall-recovery.md` §9.
- **Test cases (input -> expected)**:
  - Models & inbox: `SessionId` rejects empty, leading `-`/`.`, `..`, `/`, len `> 128`; accepts valid 1..=128 chars; `MemStore` parity; `_rielaInput` deduplicates identical nested payloads with `$rielaElidedKeys` / `$rielaSameAs`; `ReviewFinding` extraction and projection diagnostics.
  - Contracts & events: `FollowUpSender` rejects empty `BackendSessionId` and propagates child `CancellationToken` cancellation; `PluginResolver` binds `AuthorizedPluginTarget`; all 5 D18 stall `RunEvent` variants serialize with exact wire keys (`idleSeconds`, `consecutiveNudges`, `handoverRestarts`, `nudgeIndex`, `nudgePrompt`, `restartIndex`, `handoverRestartIndex`, `previousExecutionId`).
  - Output schema: all 21 JSON Schema keywords, `completion_passed == false` gate, top-level non-object schema rejected, grapheme-cluster length (`e\u{0301}` = 1, flag pair = 1, ZWJ sequence = 1), integer vs float (`1.0` vs `1.5`), `anyOf`/`oneOf`/`allOf`, `uniqueItems`.
  - Canonical regex vectors (`p4-session-store.md` matrix): `a.b` matches `"a\rb"` and rejects `"a\nb"`; `a{1,2}+a` matches `"aaa"`, rejects `"aa"`; `a++b` matches `"aaab"`; `a*+a` rejects `"aaa"`; `a?+a` matches `"aa"`, rejects `"a"`; `(?>a+)b` matches `"aaab"`, `(?>a+)a` rejects `"aaa"`; catastrophic backtracking `(a+)+b` on long `"a...a!"` yields `Err(OutputSchemaError::PatternMatchTimeout { .. })`; escaped `\++` and class `[a++]` unaffected by normalization; differential tests confirm fast `regex` and bounded `fancy-regex` agree on eligible subset.
  - Candidate extraction & publication: complete JSON > json fence > generic fence > balanced object scanner; strict ordering (`Reconciler -> Decider -> Stage -> PreCommitHook -> Commit`) and rollback on hook error or `PatternMatchTimeout` with zero committed messages.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-session --lib --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-session -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-session --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-session --locked`
- `CARGO_TERM_QUIET=true cargo tree -p noko-session -e normal` -> confirms zero `rusqlite`, `noko-sqlitex`, `noko-memory`, or `noko-store-sqlite` dependencies.

### Completion Criteria

- [ ] Pure `noko-session` models, inbox, `MemStore`, contracts, `RunEvent`, 21-keyword + canonical regex `outputschema`, and staged `publication` implemented
- [ ] Zero SQLite dependencies or features in `crates/core/noko-session`
- [ ] All regex, grapheme, inbox, contract, and publication test cases pass
- [ ] Every `.rs` file is strictly `< 1000` lines, `unsafe_code = "forbid"`, zero `std::env`, zero `"gateway"` in diagnostics
- [ ] All scoped verification commands pass with exit code `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-workflow-runner.md` (§2 Rule 5, §5.1, §5.3), `design-node-stall-recovery.md` (§6, §9), and `p4-session-store.md` (S1–S2).
- Pending Wave 3 execution after `p4a-02-noko-workflow`.
