# IMPL-04B Wave 3: Distributed Controller, Queued Dispatcher, and Confined Worker (noko-distributed)

**Plan ID**: `p4b-06-noko-distributed`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p4-distributed-controller-worker.md` (Tasks D1–D5)
**Depends On**: `p4b-02-noko-session-contracts`
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §7.1 Placed Execution, §9.1–9.3); `design-docs/specs/decisions.md` (`D12`, `D15`, `D19`, `D20`, `D21`); `formal/NokoSpec/Core/DistributedLeaseFence.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/core/noko-distributed` (strictly SQLite-free) providing the file-backed fenced `JobController`, atomic canonical snapshot & digest-addressed job archive, pre-materialization export-contract `ArtifactStore`, `W5-DES-01` cycle-safe descendant cancellation stop-proof, `QueuedNodeExecutor` preserving controller preflight `AuthorizedPluginTarget` (`IMPL-04B-DR-04`), and `W5-DES-02` / `W5-DES-04` / `IMPL-04B-DR-01` confined `WorkerExecutor` & `WorkerLoop`.

### Write Ownership

- **writePaths**: `crates/core/noko-distributed/src`, `crates/core/noko-distributed/tests`, `crates/core/noko-session/src/contracts.rs`, `crates/core/noko-session/tests/phase4b_contracts.rs`, `impl-plans/active/p4b-06-noko-distributed.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, `crates/core/noko-workflow/`, or any file outside `crates/core/noko-distributed/{src,tests}` and the two exact Round 1 amendment files (`crates/core/noko-session/src/contracts.rs`, `crates/core/noko-session/tests/phase4b_contracts.rs`).
- Do NOT modify `PluginExecutionRequest` struct fields or break existing `PluginExecutor::execute` implementations in `noko-session` or downstream crates.
- Do NOT add SQLite dependencies to `noko-distributed`.
- Do NOT delegate worker plugin authorization to `noko_workflow::plugin::bind_plugin` (`IMPL-04B-DR-01`); implement worker-owned `canonical_id` uniqueness selection strictly before inspecting job commitments.
- Do NOT materialize ANY artifact file or mutate the controller snapshot before validating the entire artifact export contract.
- Do NOT use `unsafe`, `std::env` in `src/`, or `"gateway"` in diagnostics; keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Placement & export validation: `crates/core/noko-workflow/src/placement.rs:{Placement, validate_placement}`.
- Trusted plugin types: `crates/core/noko-workflow/src/plugin.rs:{PluginCatalog, ResolvedPluginAction, AuthorizedPluginTarget}`.
- Shared session contracts: `crates/core/noko-session/src/contracts.rs:{PluginResolver, PluginExecutor, PluginExecutionRequest, NodeOutcome}` and `crates/core/noko-session/src/model.rs:{ExecutionStatus::Skipped, FailureKind::PolicyBlocked}`.
- Advisory re-entrant locking & symlink-safe pinned roots: `crates/foundation/noko-flock/src/lib.rs:{LockFile, LockMode, LockRegistry}` and `crates/foundation/noko-fsafe/src/root.rs:Root`.
- Formal state machine & theorems: `formal/NokoSpec/Core/DistributedLeaseFence.lean`.
- Umbrella specification: `impl-plans/active/p4-distributed-controller-worker.md`.

---

## 3. Deliverables and Contracts

Organize into focused submodules under `crates/core/noko-distributed/src/` (`lib.rs`, `error.rs`, `model.rs`, `store.rs`, `artifact.rs`, `controller/{mod,fence,stop_proof}.rs`, `dispatch.rs`, `worker/{mod,auth,loop_runner}.rs`) so every file stays `< 1000` lines:

### 3.1 Models, Cross-Process Store Lock, Atomic Snapshot, Archive, and Artifact Store (`model.rs`, `store.rs`, `artifact.rs`)

- `JobStatus::{Queued, Leased, Succeeded, Failed, Cancelled, Lost}` (`is_terminal` iff `Succeeded | Failed | Cancelled | Lost`).
- `Lease { worker_id, incarnation, token, expires_at }`, `LeaseCredentials { worker_id, incarnation, token }`, `Job { id, status, request, lease, result, stopped_at, events, event_count, archived }`, `JobRequest` (typed `NodeRequest` carrying `execution_key`, `placement`, `node_kind`, `plugin_id`, optional `preflight_plugin_target: Option<AuthorizedPluginTarget>`, optional `version`/`integrity_digest` commitments, `input`, `exports`; or untyped raw request), `JobResult { outcome: JobOutcome, output: Value, artifacts: Vec<ReturnedArtifact>, error: Option<String> }`, `JobEvent { seq: u64, kind: String, payload: Value, timestamp }`.
  - **Crate-local lossless serde adapter for `Option<AuthorizedPluginTarget>`**: `noko_workflow::plugin::AuthorizedPluginTarget` derives only `Debug, Clone, PartialEq, Eq` (no `serde::Serialize`/`serde::Deserialize`), and `crates/core/noko-workflow/` MUST remain unmodified. Therefore `noko-distributed` MUST serialize/deserialize `preflight_plugin_target: Option<AuthorizedPluginTarget>` via a crate-local serde helper module (`#[serde(with = "...")]` or internal wire DTO with lossless `From`/`TryFrom` conversions preserving exact `BuiltIn { canonical_id }` and `ManifestAction { package_id, action_name, version, integrity_digest }` variants and fields, validating `PluginId::new` on deserialization).
- `StoreLock` over `noko-flock` (`<file>.lock`, cross-process `flock` with injected re-entrant `LockRegistry`/`HeldToken`).
- File layout:
  - `<file>`: canonical sorted-key JSON (`version: 1`), atomically persisted via `noko-fsafe` `0600` temp file -> `fsync` -> rename.
  - `<file>.history/<digest>`: digest-addressed terminal job archives; retain newest 16 eligible terminal jobs inline in `<file>`; **never** archive an unacknowledged cancelled claimed job (`status == Cancelled && lease.is_some() && stopped_at.is_none()`).
  - `<file>.artifacts/<sha256>`: `0700` pinned no-follow directory (`noko_fsafe::Root`).
- Fail-closed capacity limits (`DistributedError::StoreCapacityExceeded`, never truncating): `10_000` jobs, `32` active, `16` retained inline terminal, `512 MiB` snapshot, `1 GiB` archive, `5 MiB` job, `1 MiB` payload, `1_024` workers, worker capacity `1..=1024`.
- Pure `decide_complete(job, credentials, current_incarnation, now, result)` matching `DistributedLeaseFence.lean`:
  - Export-contract authorization **before** writing any file or mutating snapshot: validate `outcome`, encoded result size, `artifacts.len() <= 16`, aggregate bytes `<= 512 KiB`, safe workspace-relative paths (via `validate_placement`-compatible rules), and computed SHA-256 (always naming files by controller-computed SHA-256 over received bytes, never trusting worker text).
  - Successful typed `NodeRequest` job: returned artifact paths MUST match the exact set of unique safe requested `exports` (no missing, no extra, no duplicates). Failed job (typed or untyped) or untyped raw job: MUST return **zero** artifacts. Any violation returns `InvalidJob` leaving snapshot and `<file>.artifacts/` untouched.

### 3.2 Fenced `JobController` and `W5-DES-01` Descendant Stop-Proof (`controller/{mod,fence,stop_proof}.rs`)

- `FileJobController` implementing `JobController` with injected `Clock`:
  - `register`: validates `capacity in 1..=1024`, mints fresh `IncarnationId`, marks all prior `Leased` jobs of that worker `Lost`.
  - `enqueue`, `claim` (enforcing `active_leased_by_worker < registration.capacity`), `cancel` (`Queued -> Cancelled` with `lease = None`; `Leased -> Cancelled` preserving `lease`; terminal statuses absorbing).
  - `renew` and `append_events`: require current incarnation (`StaleWorker`), active non-expired `Leased` after expiry processing, and matching `(worker_id, incarnation, token)` (`StaleLease`). `append_events` enforces `<= 16` events/call, `<= 16 KiB`/event, contiguous `seq`, idempotent identical replay, `ConflictingJob` on divergent seq replay, retaining trailing `128` events with exact total `event_count`.
  - `complete`: checks current incarnation (`StaleWorker`), expires overdue leases, checks matching `(worker_id, incarnation, token)` (`StaleLease`); if `job.result` already persisted (including archived lookup), identical `JobResult` returns idempotently (`Ok`) and differing returns `ConflictingResult`; only when `job.result` is absent does it require active non-expired `Leased` + passing export-contract validation before materializing artifacts and committing terminal status.
  - `acknowledge_stopped`: checks current incarnation (`StaleWorker`), rejects archived jobs (`StaleLease`), requires `job.status == Cancelled` and matching original `(worker_id, incarnation, token)` (`StaleLease`) **without** rejecting an expired lease timestamp; stamps `stopped_at` idempotently.
- `SessionTreeReader` trait (`nested_child_session_ids`, `load_strict_read_only`) and `proves_cancellation_stopped(session_id, now, remote_steps, tree)`:
  - Cycle-safe traversal from `session_id` over `SessionTreeReader`; any unreadable tree/snapshot/store fails closed (`Err`).
  - For each visited snapshot, derive `expected_jobs` as `<visited_session_id>/<execution_id>` where `exec.imported_from().is_none() && exec.status != ExecutionStatus::Skipped && remote_steps[workflow_id].contains(step_id)`.
  - Expire overdue leases at `now`; gather `owned_jobs` whose `<session_id>/` prefix is in `visited`.
  - Return `Ok(true)` **iff** every ID in `expected_jobs` is present in `owned_jobs` AND every job in `owned_jobs` is `Succeeded | Failed` OR (`Cancelled && (lease.is_none() || stopped_at.is_some())`).

### 3.3 `QueuedNodeExecutor`, Confined `WorkerExecutor` (`IMPL-04B-DR-01`, `IMPL-04B-DR-04`), and `WorkerLoop` (`dispatch.rs`, `worker/{mod,auth,loop_runner}.rs`)

- `QueuedNodeExecutor`:
  - Enforces future deadline (default `300s`), validates `exports` via `validate_placement` before attach, preserves controller preflight `preflight_plugin_target: Option<AuthorizedPluginTarget>` unchanged in placed workflow plugin job payloads (`IMPL-04B-DR-04`), polls every `100ms` via injected `Clock`, emits `riela-worker` events (`remote.assignment`, `remote.event_gap`, relayed events, `remote.artifact`), cancels on error, and on caller cancellation waits up to `20s` outside the cancelled token for proven worker stop (failing with `"remote cancellation has no proven worker stop"` if unproven).
- `WorkerExecutor`:
  - Confines workspace path traversal inside `noko_fsafe::Root` (`O_NOFOLLOW`; rejects symlinks and lexical escapes with `FailureKind::PolicyBlocked`).
  - Holds operator-controlled state: `allowed_plugins: BTreeSet<PluginId>` (default empty), worker-owned `PluginCatalog` + `Vec<ResolvedPluginAction>` (never from remote jobs), `resolver: Option<Arc<dyn PluginResolver>>`, `executor: Option<Arc<dyn PluginExecutor>>`.
  - Exact authorization sequence (`worker/auth.rs`, **zero calls** to `PluginResolver` or `PluginExecutor` on any denial, returning `FailureKind::PolicyBlocked`):
    1. Normalize incoming plugin ID from `vemna/`/`riela/` to canonical `noko/` (for both built-in and manifest plugins).
    2. Reject privileged denylist (`noko/git-commit`, `noko/git-push`, `noko/workflow-create-register-run`, including legacy aliases).
    3. Require normalized canonical ID in worker-owned `allowed_plugins`.
    4. **Worker-owned canonical-ID selection BEFORE inspecting any job commitments**: collect all worker-owned enabled candidates whose trusted canonical ID equals normalized ID (`BuiltIn { canonical_id }` if in `catalog.allowed`, plus `ManifestAction { package_id, action_name, version, integrity_digest }` for each `action` where `action.enabled && action.canonical_id == canonical_id`). Require `total_candidates == 1` (`0` or `> 1` -> `PolicyBlocked`, even when job supplies `version`/`integrity_digest` matching only one).
    5. **Post-selection verification (`IMPL-04B-DR-04`)**:
       - For placed workflow plugin jobs (typed `NodeRequest` plugin jobs): require `preflight_plugin_target` to be `Some(claimed)` AND structurally equal to `verified_target` (omission or version/digest/package/action/kind drift -> `PolicyBlocked`).
       - For non-workflow/raw direct worker plugin jobs: if a claimed target descriptor is present, require structural equality with `verified_target`; if `version`/`integrity_digest` commitment is present, require `ManifestAction` with exact match.
    6. Require **both** `resolver.is_some()` AND `executor.is_some()` (`PolicyBlocked` if either absent).
    7. Call `resolver.resolve(&verified_target)` and verify returned `PluginAction.target == verified_target` (any error or mismatch -> `PolicyBlocked` with zero `PluginExecutor` calls and zero plugin events emitted), then call `executor.execute_with_events(&verified_target, &request, plugin_event_sink)` (which defaults to `executor.execute(&verified_target, &request)` for implementations without streaming events).
    8. Reject any plugin output containing `runtime_finalization_token` with `FailureKind::PolicyBlocked`.
- `WorkerLoop`: registers, claims, renews lease at `lease / 3` via injected `Clock`, batches `<= 16` events (for operator non-plugin/raw jobs AND authorized plugin jobs via `PluginEventSink` bridged to the bounded `WorkerEventSender`), cancels immediately on `StaleLease`/`StaleWorker`, completes, and acknowledges stop at most once on cancellation.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT edit `crates/core/noko-workflow/src/plugin.rs` to add `Serialize`/`Deserialize` to `AuthorizedPluginTarget`; use the crate-local lossless serde adapter (`#[serde(with = "...")]` or internal DTO) in `noko-distributed` so `preflight_plugin_target: Option<AuthorizedPluginTarget>` round-trips cleanly with exact structural equality (`IMPL-04B-DR-04`).
  - Never call `noko_workflow::plugin::bind_plugin` in `WorkerExecutor` (it matches `package_id/action_name` without checking `canonical_id` and filters job commitments before ambiguity).
  - Never conflate live lease checks with persisted `Complete` replay or post-expiry `AcknowledgeStopped`.
  - Never infer stop-proof from a missing job or `JobStatus::Lost`.
  - Validate the entire artifact export set before writing the first artifact file.
  - Use `std::env::current_exe()` ONLY inside `tests/` (never `src/`) for the real two-process lock & controller/worker integration test.
- **Test cases (`crates/core/noko-distributed/tests/{controller,stop_proof,worker_auth,two_process}.rs`, input -> expected)**:
  - Persistence & limits: re-entrant lock guard, two-process lock contention preserving updates, `0600`/`0700` & symlink rejection, canonical sorted-key JSON, **controller store save + reload canonical JSON round-trip equality for `preflight_plugin_target` across `None`, `BuiltIn`, and `ManifestAction` variants**, archive exclusion of unacknowledged cancelled claim, every capacity boundary (`StoreCapacityExceeded`).
  - Artifacts: exact exports pass; missing, extra, duplicate, unsafe path, count `> 16`, size `> 512 KiB`, digest mismatch, failed-job artifacts, and untyped-job artifacts each return `InvalidJob` with zero files written and zero snapshot mutation.
  - Fencing (`DistributedLeaseFence.lean` traceability): absorbing terminals, re-register marks old leases `Lost`, stale incarnation/token rejected, identical `Complete` replay (including archived) succeeds idempotently, divergent `Complete` returns `ConflictingResult`, post-expiry `AcknowledgeStopped` succeeds while archived/stale fails, contiguous event sequence & trailing 128 retention with exact `event_count`.
  - Stop-proof (`W5-DES-01`): missing parent/descendant expected job -> `false`; cycle in tree -> terminates; unreadable store/tree -> `Err`; imported and `ExecutionStatus::Skipped` executions create zero expected jobs; `Lost`, `Queued`, `Leased`, unacknowledged claimed `Cancelled` -> `false`; unclaimed queued `Cancelled` and acknowledged claimed `Cancelled` -> `true`.
  - Worker auth (`W5-DES-02`, `W5-DES-04`, `IMPL-04B-DR-01`, `IMPL-04B-DR-04`): empty allowlist; legacy `vemna/`/`riela/` aliases; privileged denylist; payload elevation; `runtime_finalization_token` output; **canonical-ID mismatch** (`canonical_id = other/write`, `package_id = pkg`, `action_name = read` under allowlisted `pkg/read`) -> `PolicyBlocked` + 0 resolver/executor calls; **job-filtered ambiguity** (two enabled `pkg/read` worker records + job supplying version/digest matching one) -> `PolicyBlocked` + 0 calls; **claimed target/commitment mismatch** -> `PolicyBlocked` + 0 calls; **missing resolver** (`resolver: None` + configured executor) and **missing executor** -> `PolicyBlocked` + 0 calls; **placed-workflow missing preflight descriptor** -> `PolicyBlocked` + 0 calls; **placed-workflow version/digest drift** (preflight v1/A vs worker v2/B) -> `PolicyBlocked` + 0 calls; **valid exact-target execution** (placed & direct) -> resolves and executes exact unchanged target.
  - Dispatcher & two-process end-to-end: future deadline, 20s unmasked stop-proof success & timeout failure, and actual two-process controller + worker run delivering events and authorized artifacts.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-session -p noko-distributed --all-targets --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-session -p noko-distributed -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-session -p noko-distributed --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-session -p noko-distributed --locked`
- `CARGO_TERM_QUIET=true cargo tree --locked --all-features -p noko-session -e normal` -> confirms zero SQLite / `libsqlite3-sys` dependencies.
- `CARGO_TERM_QUIET=true cargo tree --locked --all-features -p noko-distributed -e normal` -> confirms zero SQLite / `libsqlite3-sys` dependencies.

### Completion Criteria

- [x] Additive `PluginExecutionEvent`, `PluginEventSink`, and defaulted `PluginExecutor::execute_with_events` implemented in `crates/core/noko-session/src/contracts.rs` without breaking `PluginExecutionRequest` or existing `PluginExecutor` impls
- [x] All D1–D5 modules (`model`, `store`, `artifact`, `controller`, `dispatch`, `worker`) implemented matching `DistributedLeaseFence.lean`, including authorized plugin event relay through `WorkerLoop`
- [x] All `W5-DES-01`, `W5-DES-02`, `W5-DES-04`, `IMPL-04B-DR-01`, `IMPL-04B-DR-04`, isolated aggregate artifact-byte limit, capacity/crash boundary, plugin-event relay, and real two-process lock-contention + end-to-end integration tests pass
- [x] Every `.rs` file is `< 1000` lines, `unsafe_code = "forbid"`, zero `std::env` in `src/`; Progress Log updated

---

## Amendment 2026-11-29 (blocked-wave-scope-or-contract, round 1)

- **Blocker Resolved**: `p4b-06-noko-distributed` reported that `PluginExecutor` in `crates/core/noko-session/src/contracts.rs` had no event-producing seam for relaying plugin execution events through `WorkerLoop`, and `crates/core/noko-session/src/contracts.rs` was outside `p4b-06` `writePaths`.
- **Authorized Extra `writePaths`**: Added exact repository-relative files `crates/core/noko-session/src/contracts.rs` and `crates/core/noko-session/tests/phase4b_contracts.rs` to `p4b-06-noko-distributed` (zero `Cargo.toml`/`Cargo.lock` edits; `p4b-03-noko-store-sqlite-extensions` ordered after `p4b-06` via `dependsOn` to avoid any concurrent `noko-session` compilation clash).
- **Additive Session Contract (`crates/core/noko-session/src/contracts.rs`)**:
  ```rust
  #[derive(Debug, Clone, PartialEq)]
  pub struct PluginExecutionEvent {
      pub kind: String,
      pub payload: Value,
  }
  pub trait PluginEventSink: Send + Sync {
      fn emit<'a>(&'a self, event: PluginExecutionEvent) -> AdapterFuture<'a, ()>;
  }
  // Defaulted method added to existing PluginExecutor trait (preserves object safety & existing impls):
  // fn execute_with_events<'a>(
  //     &'a self,
  //     target: &'a AuthorizedPluginTarget,
  //     request: &'a PluginExecutionRequest,
  //     _events: Option<std::sync::Arc<dyn PluginEventSink>>,
  // ) -> AdapterFuture<'a, NodeOutcome> { self.execute(target, request) }
  ```
  - Uses existing `AdapterFuture<'a, ()>` and `std::sync::Arc` with ZERO new dependencies in `crates/core/noko-session/Cargo.toml`.
  - `WorkerExecutor::execute_plugin_with_events` bridges `Option<WorkerEventSender>` to `Option<Arc<dyn PluginEventSink>>` (mapping closed channel to `AdapterError`) and calls `executor.execute_with_events(&target, request, sink)` strictly AFTER authorization and `resolver.resolve(&target)` succeed (denied plugins still produce zero resolver calls, zero executor calls, and zero relayed events).
- **Remaining Plan §4 Verification Items to Complete in This Run**:
  - Add object-safety + event-emission regression in `crates/core/noko-session/tests/phase4b_contracts.rs` covering `PluginExecutor::execute_with_events` (both default delegation and streaming `PluginEventSink`).
  - Add `WorkerLoop` plugin event relay test (including `> 16` events batched into `<= 16`/call with contiguous `seq`, and zero events relayed on `PolicyBlocked` denial) in `crates/core/noko-distributed/tests/worker_events.rs`.
  - Isolate the `512 KiB` aggregate artifact-byte limit independently from the `1 MiB` encoded payload limit (e.g., multiple small/medium artifacts whose raw byte sum exceeds `512 KiB` while encoded JSON stays below `1 MiB`, asserting `InvalidJob` with zero files written and zero snapshot mutation).
  - Add independent two-process lock contention test (spawned child binary via `std::env::current_exe()` in `tests/` contending on `<file>.lock` and verifying all updates survive without corruption) plus crash-around-temp/rename recovery verification, then clear the incomplete status once all completion criteria pass.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §7.1, §9, `IMPL-04B-DR-01`, `IMPL-04B-DR-04`), `impl-plans/active/p4-distributed-controller-worker.md`, and `formal/NokoSpec/Core/DistributedLeaseFence.lean`.
- Pending Wave 3 execution after `p4b-02-noko-session-contracts`.

### Session: 2026-11-29 (Step 6 Partial Implementation)
- Added initial job models, target serialization, store and artifact primitives, worker authorization, and fencing decisions with focused tests.
- D1–D5 remain incomplete: file-backed controller and archive, stop proof, queued dispatch, worker loop, and required integration and regression coverage still need implementation. Completion criteria remain unchecked.

### Session: 2026-11-29 (Step 6 Continuation 1)
- Added file-backed controller transitions, archive and locked stop-proof integration, queued dispatch, worker loop, and focused controller, worker, subprocess, stop-proof, dispatch, target round-trip and artifact tests.
- Completion criteria remain open: complete capacity and crash behavior, full event and worker regression matrix, dispatcher cancellation timeout coverage, and formal lease-fence conformance still require work and verification.
- Fixed a cancellation/completion race and worker placement selection; final scoped check, format, clippy, nextest (28 passed), and dependency-tree gates passed. Archive orphan capacity accounting and unsupported raw/non-plugin execution remain unresolved.

### Session: 2026-11-29 (Step 6 Continuation 2)
- Added operator-owned raw and non-plugin execution, archive inventory and capacity preflight, cancellation timeout and authorization regressions.
- Scoped check, format, clippy, nextest (39 passed), and dependency tree gates passed. Completion criteria remain open pending the full capacity, crash and artifact rejection matrix and final lease-fence conformance review.

### Session: 2026-11-29 (Step 6 Redispatch)
- Added operator event relay with bounded batches and group-aware registration, plus controller artifact rejection, capacity, archive and persisted fencing regressions.
- Scoped pre-format checks passed except formatting; 46 tests passed. Final-source verification follows. Completion remains open: the full capacity and crash matrix, independent process lock contention, and plugin event production are not established.

### Session: 2026-11-29 (Step 6 Amendment Redispatch)
- Added the backward-compatible plugin event sink and default executor method, authorized worker relay, and event batching and denial regressions.
- Added distinct aggregate artifact-limit and cross-process lock-contention tests. JSON byte arrays exceeding the aggregate limit necessarily exceed the encoded limit; aggregate validation now runs first so its rejection is observable.
- Added subprocess crash tests at the temporary-write and rename hooks, followed by snapshot reopening and subsequent writes. Scoped check, format, clippy, dependency trees, and nextest (89 passed) succeeded. Completion criteria remain open pending a full capacity-boundary assessment; formal reviews and integration remain downstream.

### Session: 2026-11-29 (Step 6 Capacity Continuation)
- Added exact and over-limit coverage for snapshot reads, encoded jobs and results, event size and batch count, and artifact count; oversized snapshot reads now return `StoreCapacityExceeded` through the controller.
- All six scoped verification gates passed; nextest ran 94 tests with zero failures. Independent review and integration remain downstream.

### Session: 2026-11-29 (Test Integrity Revision)
- Corrected the earlier artifact-limit conclusion: canonical base64 now keeps valid 512 KiB artifact results below the encoded limit while legacy numeric arrays remain readable. Exact and over-limit controller tests verify materialization and rejection.
- Added deterministic dispatcher and controller stop-proof regressions, plus worker authorization, confinement, unsafe-export, and file-mode assertions.
- All six scoped gates passed; nextest ran 104 tests with no failures. Independent re-review remains downstream.

### Session: 2026-11-29 (Adversarial Review Revision)
- Preserved lease-renewal deadlines during event streaming, closed the event receiver before waiting on cancelled executions, and acknowledged stopped jobs on trailing relay errors.
- Sampled controller time under the store lock and added streaming, full-channel cancellation, trailing-event, and contended lease-expiry regressions.
- All six scoped verification gates passed; nextest ran 109 tests with zero failures. Independent re-review remains downstream.
