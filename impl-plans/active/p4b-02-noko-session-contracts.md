# IMPL-04B Wave 2: Additive Phase 4B Contracts in noko-session

**Plan ID**: `p4b-02-noko-session-contracts`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p4-runner-core.md`, `impl-plans/active/p4-runner-nested-fanout.md`, `impl-plans/active/p4-distributed-controller-worker.md`, `impl-plans/active/p4-specialist-surface-observe.md`
**Depends On**: `p4b-01-workspace-scaffolds-archtest`
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §5.3, §7.1, §8.1, §9.2–9.3, §10.2); `design-docs/specs/decisions.md` (`D15`, `D19`, `D20`, `D21`)

---

## 1. Intent, Context, and Ownership

Add the narrow, backward-compatible Phase 4B contract extensions to `crates/core/noko-session` (preserving zero SQLite dependencies and keeping `noko-store-sqlite` compiling cleanly across Wave 2 via a minimal 2-line compile-continuity initializer update in `crates/core/noko-store-sqlite/src/journal.rs:59-62`):

1. Add `ExecutionStatus::Skipped` to `noko_session::model::ExecutionStatus`.
2. Extend `NestedInvocation` with optional serde-default fields `recovery_reason: Option<String>` and `terminal_receipt_digest: Option<String>` (read-compatible with existing Phase 4A `entry_json` rows), update ONLY the exhaustive `NestedInvocation` struct literal in `crates/core/noko-store-sqlite/src/journal.rs:59-62` (`journal::reserve`) to initialize `recovery_reason: None, terminal_receipt_digest: None` for Wave 2 compile continuity, and extend `NestedInvocationStore` with `list_by_parent`, `ensure_child_allowed`, `attach`, `hydrate`, atomic `require_recovery(key, reason)`, atomic `record_child_terminal(key, root_session_id, terminal_receipt_bytes)`, and separate atomic `commit_nested_publication` — providing safe default `Err(StoreError::Backend("unsupported nested store operation".into()))` trait bodies (overridden completely on `MemStore` here, and overridden atomically on `SqliteStore` in Wave 3 `p4b-03`).
3. Extend `SnapshotLoader` with `list_child_snapshots(&self, parent_id: &SessionId) -> Result<Vec<SessionSnapshot>, StoreError>` (safe default body; overridden completely on `MemStore` here and on `SqliteStore` in Wave 3 `p4b-03`).
4. Add object-safe async `PluginExecutor` and `PluginExecutionRequest` to `noko_session::contracts` while keeping existing sync `PluginResolver` intact.
5. Add typed `StepExecution` metadata accessors for runner/recovery/stall fields (`importedFrom`, `recentBackendEvents`, `streamedResponseText`, `pendingRoutePublication`, `completesRootWithoutOutput`) without breaking existing `StepExecution` JSON serialization.

### Write Ownership

- **writePaths**: `crates/core/noko-session/src`, `crates/core/noko-session/tests`, `crates/core/noko-store-sqlite/src/journal.rs`, `impl-plans/active/p4b-02-noko-session-contracts.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, any file in `crates/core/noko-store-sqlite/` other than the minimal 2-line `recovery_reason: None, terminal_receipt_digest: None` struct-literal initializer update in `crates/core/noko-store-sqlite/src/journal.rs:59-62`, or any other crate.
- Do NOT introduce any SQLite dependency or Cargo feature into `crates/core/noko-session`.
- Do NOT break existing Phase 4A public signatures, tests, or `NestedInvocation` / `StepExecution` JSON round-trips.
- Do NOT omit default bodies on newly added `NestedInvocationStore` / `SnapshotLoader` methods (so `noko-store-sqlite` compiles cleanly in Wave 2 before `p4b-03` overrides them in Wave 3).
- Do NOT use `unsafe`, `std::env` in `src/`, or `"gateway"` in diagnostics; keep every `.rs` file `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Models and `InvocationKey::derive`: `crates/core/noko-session/src/model.rs:80-258`.
- Pure store traits and `MemStore`: `crates/core/noko-session/src/store.rs:54-138`.
- Object-safe boxed-future contracts (`AdapterFuture`, `FollowUpSender`, `PluginResolver`): `crates/core/noko-session/src/contracts.rs:1-82`.
- Existing SQLite journal semantics to match in `MemStore`: `crates/core/noko-store-sqlite/src/journal.rs:26-214`.

---

## 3. Deliverables and Contracts

### 3.1 `crates/core/noko-session/src/model.rs`

- Add `ExecutionStatus::Skipped` (`"skipped"` under `rename_all = "camelCase"`).
- Extend `NestedInvocation` with:
  ```rust
  #[serde(default, skip_serializing_if = "Option::is_none")]
  pub recovery_reason: Option<String>,
  #[serde(default, skip_serializing_if = "Option::is_none")]
  pub terminal_receipt_digest: Option<String>,
  ```
- Add `NestedInvocation::is_fenced(&self) -> bool` returning `self.phase == NestedInvocationPhase::RecoveryRequired || self.recovery_reason.is_some()` and `NestedInvocation::effective_recovery_reason(&self) -> Option<&str>` (returning recorded reason or a deterministic fallback diagnostic `"recovery_required: legacy fence without recorded reason"` when `phase == RecoveryRequired && recovery_reason.is_none()`).
- Add `InvocationKey::parent_communication_id(&self) -> Result<CommunicationId, StoreError>` validating 64 lowercase hex chars and returning `nested-<first 32 hex>`.
- Add typed helpers on `StepExecution` reading/writing `self.metadata` object keys: `imported_from` (`"importedFrom"`), `recent_backend_events` (`"recentBackendEvents"`), `streamed_response_text` (`"streamedResponseText"`), `pending_route_publication` (`"pendingRoutePublication"`), `completes_root_without_output` (`"completesRootWithoutOutput"`).
- **Minimal Wave 2 compile-continuity update (`crates/core/noko-store-sqlite/src/journal.rs:59-62`)**: Update ONLY the `NestedInvocation` struct literal inside `journal::reserve` to initialize `recovery_reason: None` and `terminal_receipt_digest: None` so `noko-store-sqlite` compiles cleanly in Wave 2 before Wave 3 (`p4b-03`) implements the SQLite journal extensions. Leave all other logic in `journal.rs` untouched.

### 3.2 `crates/core/noko-session/src/store.rs`

- Define `NestedPublicationCommit`:
  ```rust
  #[derive(Debug, Clone, PartialEq)]
  pub enum NestedJournalUpdate {
      Reserve(NestedReservation),
      Deliver { key: InvocationKey, message: WorkflowMessage },
  }
  #[derive(Debug, Clone, PartialEq)]
  pub struct NestedPublicationCommit {
      pub parent_snapshot: SessionSnapshot,
      pub update: NestedJournalUpdate,
  }
  ```
- Extend `NestedInvocationStore` (with default `Err(StoreError::Backend(...))` bodies for Wave 2 compatibility; overridden in `MemStore` here and `SqliteStore` in `p4b-03`):
  - `list_by_parent(&self, parent: &SessionId) -> Result<Vec<NestedInvocation>, StoreError>`
  - `ensure_child_allowed(&self, key: &InvocationKey) -> Result<(), StoreError>`
  - `attach(&self, key: &InvocationKey, root: &SessionId, role: &str, bytes: &[u8]) -> Result<String, StoreError>` (roles `"reservation" | "callee"` only; `"terminal"` MUST go through `record_child_terminal`)
  - `hydrate(&self, key: &InvocationKey, role: &str) -> Result<Vec<u8>, StoreError>` (roles `"reservation" | "callee" | "terminal"`, digest-verified)
  - `require_recovery(&self, key: &InvocationKey, reason: &str) -> Result<NestedInvocation, StoreError>` (atomic `RecoveryRequired` + `recovery_reason`; rejects `Delivered` with `InvocationConflict`; identical reason is idempotent; differing reason returns `InvocationConflict` without mutation)
  - `record_child_terminal(&self, key: &InvocationKey, root_session_id: &SessionId, terminal_receipt_bytes: &[u8]) -> Result<NestedInvocation, StoreError>` (atomic single-lock/tx write of `"terminal"` payload + `terminal_receipt_digest` + `ChildTerminal` phase; rejects missing `NotFound` and fenced `RecoveryRequired` with `InvocationConflict`; identical replay is idempotent; divergent bytes/root returns `InvocationConflict` without mutation; preserves `Delivered` if already delivered with identical terminal bytes)
  - `commit_nested_publication(&self, commit: &NestedPublicationCommit) -> Result<bool, StoreError>` (atomic parent snapshot save + reservation OR deterministic parent delivery `nested-<32 hex>`, returning `Ok(true)` on first delivery, `Ok(false)` on identical replay, `Err(StoreError::InvocationConflict)` on divergent message or fenced entry)
- Extend `SnapshotLoader` with:
  - `list_child_snapshots(&self, parent_id: &SessionId) -> Result<Vec<SessionSnapshot>, StoreError>` (default `Err(StoreError::Backend(...))`, overridden in `MemStore` returning snapshots where `snap.parent_session_id.as_ref() == Some(parent_id)` sorted by `(snap.created_at, snap.session_id)`).
- Implement all extended `NestedInvocationStore` and `SnapshotLoader` methods atomically on `MemStore` using a single consolidated `RwLock<MemState>` so `record_child_terminal` and `commit_nested_publication` are genuinely all-or-nothing.

### 3.3 `crates/core/noko-session/src/contracts.rs`

- Keep `PluginResolver::resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError>` unchanged.
- Add `PluginExecutionRequest` and object-safe async `PluginExecutor`:
  ```rust
  #[derive(Debug, Clone, PartialEq)]
  pub struct PluginExecutionRequest {
      pub operation_id: String,
      pub input: Value,
      pub attachments: Vec<ProjectedAttachment>,
      pub cancel: CancellationToken,
  }
  pub trait PluginExecutor: Send + Sync {
      fn execute<'a>(
          &'a self,
          target: &'a AuthorizedPluginTarget,
          request: &'a PluginExecutionRequest,
      ) -> AdapterFuture<'a, NodeOutcome>;
  }
  ```

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Use ONE `RwLock<MemState>` inside `MemStore` (not separate locks for snapshots/invocations/payloads) so `commit_nested_publication` and `record_child_terminal` cannot observe partial state or deadlock.
  - Validate `request.key == InvocationKey::derive(...)` in `MemStore::reserve` just like `noko-store-sqlite::journal::reserve`.
  - Reject `role == "terminal"` in `NestedInvocationStore::attach` (directing callers to atomic `record_child_terminal`) while still supporting `hydrate(key, "terminal")`.
  - Keep `NestedInvocation` serde backward-compatible: JSON without `recoveryReason` or `terminalReceiptDigest` must deserialize cleanly with `None`.
- **Test cases (`crates/core/noko-session/tests/phase4b_contracts.rs`, input -> expected)**:
  - `ExecutionStatus::Skipped` round-trips as `"skipped"` without affecting other variants.
  - Legacy `NestedInvocation` JSON with `phase: "recoveryRequired"` and no `recoveryReason` -> deserializes with `recovery_reason == None`, `is_fenced() == true`, `ensure_child_allowed` returns `InvocationConflict`, `effective_recovery_reason` returns deterministic fallback.
  - `MemStore::require_recovery(key, "child_running_ambiguous")`: persists reason; identical replay returns `Ok`; divergent reason returns `InvocationConflict` leaving original reason unchanged; calling on `Delivered` returns `InvocationConflict`.
  - `MemStore::record_child_terminal`: persists `"terminal"` payload, digest, and `ChildTerminal` atomically; `hydrate(key, "terminal")` returns exact verified bytes; identical replay returns `Ok`; divergent bytes return `InvocationConflict` with zero mutation; calling on `RecoveryRequired` returns `InvocationConflict`.
  - `MemStore::commit_nested_publication`: atomic reservation + parent snapshot save; atomic delivery emits 1 parent message on first call (`Ok(true)`), 0 duplicates on identical replay (`Ok(false)`), and `InvocationConflict` on divergent payload or wrong `communication_id` with parent snapshot unchanged.
  - `MemStore::list_child_snapshots`: returns children sorted by `(created_at, session_id)` and excludes non-children.
  - `PluginExecutor` object safety (`Arc<dyn PluginExecutor>`) executes with `AuthorizedPluginTarget` and returns `NodeOutcome`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-session -p noko-store-sqlite --all-targets --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-session -p noko-store-sqlite -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-session --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-session --locked`
- `CARGO_TERM_QUIET=true cargo tree --locked --all-features -p noko-session -e normal` -> confirms zero SQLite dependencies.

### Completion Criteria

- [x] `ExecutionStatus::Skipped`, `NestedInvocation` optional fields, extended `NestedInvocationStore` + `MemStore` atomic impl, `SnapshotLoader::list_child_snapshots`, `PluginExecutor`, and `StepExecution` metadata helpers implemented
- [x] Minimal 2-line compile-continuity initializer update (`recovery_reason: None, terminal_receipt_digest: None`) applied in `crates/core/noko-store-sqlite/src/journal.rs:59-62` (`journal::reserve`) and both `noko-session` and `noko-store-sqlite` pass `cargo check` and `cargo fmt --check` in Wave 2
- [x] All existing + new `phase4b_contracts.rs` tests pass under nextest; zero SQLite dependencies in `noko-session`
- [x] Every touched `.rs` file is `< 1000` lines, `unsafe_code = "forbid"`, zero `std::env` in `src/`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §8.1, `IMPL-04B-DR-01`, `IMPL-04B-DR-02`).
- Pending Wave 2 execution after `p4b-01-workspace-scaffolds-archtest`.

### Session: 2026-11-29 (Step 6 Implementation)
- Implemented the session contracts, single-lock nested journal operations, legacy fences, metadata helpers, and the two-field SQLite initializer.
- Scoped check, formatting, clippy, nextest (36 passed), and normal dependency tree passed. Logs are under `tmp/impl-04b-p4b-core-crates/p4b-02-noko-session-contracts/` (`gate-*-3.log`).
- Formal integrity and adversarial review remain downstream.
