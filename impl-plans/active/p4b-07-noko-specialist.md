# IMPL-04B Wave 4: Specialist Supervisor Store, Router, and Fenced Outbox (noko-specialist)

**Plan ID**: `p4b-07-noko-specialist`
**Status**: Ready
**Parent Umbrella**: `impl-plans/active/p4-specialist-surface-observe.md` (TASK-001–003, TASK-006 specialist portion)
**Depends On**: `[]` (`p4b-03-noko-store-sqlite-extensions` already landed at HEAD `9fc83db`; Wave 1 parallel with `p4b-08-noko-runner-core-watchdog`)
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §10.1); `design-docs/specs/decisions.md` (`D12`, `D15`, `D19`, `D21`); `formal/NokoSpec/Core/SpecialistStore.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/core/noko-specialist` sharing `<root>/runtime-message-log.sqlite` and caller-owned `noko_store_sqlite::Tx<'_>` (via `SqliteStore::transaction` / `immediate_transaction` from `p4b-03` and `RuntimeTx::save_snapshot_tx` with zero nested transactions):

1. Pure, deterministic, permutation-invariant request router (`settle`) with 512 Unicode codepoint reason truncation.
2. Relational SQLite specialist store with whole-second UTC ISO-8601 (`YYYY-MM-DDTHH:MM:SSZ`) timestamps, optimistic task versioning (`TaskVersionConflict`), atomic owner active-capacity enforcement, deterministic request deduplication / conflict rejection, strictly adjacent launch-phase fencing (`Preflighted -> LaunchAuthorized -> MonitorBound -> NodeStarted`), atomic `reserve_dispatch` (dispatch row + child `Created` snapshot via `RuntimeTx::save_snapshot_tx`), and `reopen_unstarted`.
3. Head-of-line outbox per `(task_id, destination)`, generation-fenced at-most-once `complete_delivery`, stale `Delivering -> Uncertain` fencing with zero automatic retry of `Uncertain`, `[1, 60]` second backoff clamping, and explicit uncertainty reconciliation.
4. Single-holder generation-fenced `ServiceLease`, authenticated `decide_monitor_poll`, `300s` observation freshness classifier, principal-scoped status replies (<= 20 recent tasks), deterministic clarification continuations, provider cursors, and optimistic capacity-wait reopening.

### Write Ownership

- **writePaths**: `crates/core/noko-specialist/src`, `crates/core/noko-specialist/tests`, `impl-plans/active/p4b-07-noko-specialist.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, `crates/core/noko-store-sqlite/`, or any other crate.
- Do NOT open a separate database file or nest `BEGIN`/`COMMIT` inside caller-supplied `Tx<'_>`.
- Do NOT slice Unicode reason strings by raw UTF-8 byte index (truncate strictly at 512 Unicode scalar values / `chars().take(512)`).
- Do NOT auto-retry `DeliveryState::Uncertain` deliveries or leak raw monitor control tokens in logs/replies.
- Do NOT use `unsafe`, `std::env` in `src/`, or `"gateway"` in diagnostics; keep every `.rs` file `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Shared SQLite transaction boundary: `crates/core/noko-store-sqlite/src/tx.rs:Tx`, `crates/core/noko-store-sqlite/src/session.rs:{SqliteStore, save}`, `crates/core/noko-session/src/store.rs:RuntimeTx`.
- Formal specification & theorems: `formal/NokoSpec/Core/SpecialistStore.lean` (`settle_perm_invariant`, `optimistic_version_increments_and_stale_fails`, `owner_capacity_preserved`, `non_prepared_never_relaunched`, `hol_blocks_later_while_earlier_undelivered`, `fenced_delivery_at_most_once_and_no_uncertain_retry`, `service_lease_takeover_strict_generation`, `monitor_token_fence`).
- Umbrella specification: `impl-plans/active/p4-specialist-surface-observe.md` (TASK-001–003).

---

## 3. Deliverables and Contracts

Split under `crates/core/noko-specialist/src/` (`lib.rs`, `error.rs`, `model.rs`, `router.rs`, `schema.rs`, `store.rs`, `dispatch.rs`, `delivery.rs`, `lease.rs`, `monitor.rs`, `status_reply.rs`) so every file stays `< 1000` lines:

### 3.1 Models & Pure Router (`model.rs`, `router.rs`)

- `Route::{Work, Status, Cancel}`, `DecisionKind::{Status, Claim, Clarify, Decline}`, `SpecialistDecision { specialist_id, kind, reason }`, `RoutingOutcome::{Status, RoutingClarification, NewWork(String), NeedsClarification, Unclaimed}`.
- `pub fn settle(route: Route, decisions: &[SpecialistDecision], eligible_ids: &[String], priority: &[String]) -> RoutingOutcome`:
  - `Status | Cancel` -> `RoutingOutcome::Status`.
  - For `Work`: discard decisions whose `specialist_id` is not in `eligible_ids`; deduplicate claimants; if eligible `Status` AND eligible `Claim` exist -> `RoutingClarification`; else if eligible `Status` exists -> `Status`; else select earliest claimant in `priority` (unlisted last, ties broken lexicographically by `specialist_id`) -> `NewWork(owner)`; else `NeedsClarification` if any eligible `Clarify`, else `Unclaimed`.
- `pub fn truncate_reason(reason: &str) -> String`: caps strictly at 512 Unicode scalar values (`chars().take(512)`).
- `pub fn format_utc_seconds(ts: DateTime<Utc>) -> String`: exact `YYYY-MM-DDTHH:MM:SSZ` formatting for lexicographic SQL comparisons.

### 3.2 Relational Store, Dispatch Fencing, and Head-of-Line Outbox (`schema.rs`, `store.rs`, `dispatch.rs`, `delivery.rs`)

- `TaskState::{Queued, Running, NeedsClarification, CancelRequested, Completed, Failed, Cancelled}` (active capacity states: `Queued | Running | NeedsClarification | CancelRequested`).
- `LaunchPhase::{Preflighted, LaunchAuthorized, MonitorBound, NodeStarted}`, `DispatchState::{Prepared, Running, Completed, RecoveryRequired}`, `DeliveryState::{Pending, Delivering, Delivered, RetryableFailure, PermanentFailure, Uncertain}`.
- `SpecialistError::{TaskVersionConflict, CapacityExceeded, InvalidTransition, DeliveryFence, Conflict(String), NotFound, InvalidLaunchPhase, Store(String)}`.
- `SqliteSpecialistStore`: operates over shared `noko_store_sqlite::SqliteStore` and exposes caller-`Tx<'_>` methods (`init_schema_tx`, `ingest_request_tx`, `claim_tx`, `transition_tx`, `reserve_dispatch_tx`, `advance_launch_phase_tx`, `reopen_unstarted_tx`, `select_outbox_head_tx`, `begin_delivery_tx`, `complete_delivery_tx`, `fail_delivery_tx`, `fence_stale_delivering_tx`, `reconcile_uncertain_tx`, plus convenience wrappers acquiring `SqliteStore::immediate_transaction`):
  - Optimistic concurrency: every task mutation checks `expected_version`, increments `version` by exactly `1`, and writes task + outbox rows in one transaction; stale version returns `TaskVersionConflict` with zero changes.
  - Owner capacity: counts active `{Queued, Running, NeedsClarification, CancelRequested}` rows atomically inside the `BEGIN IMMEDIATE` transaction before admitting a claim/assignment (`CapacityExceeded`).
  - Deterministic request intake deduplication (SHA-256 over canonical inputs); identical replay is idempotent, conflicting payload returns `Conflict`.
  - `reserve_dispatch_tx(tx: &mut Tx<'_>, ...)`: inserts dispatch row (`DispatchState::Prepared`, `LaunchPhase::Preflighted`) AND saves the child `Created` `SessionSnapshot` via `RuntimeTx::save_snapshot_tx(tx, child)` in the SAME `Tx<'_>` (rollback leaves neither).
  - Strictly adjacent launch-phase advancement ONLY (`Preflighted -> LaunchAuthorized`, `LaunchAuthorized -> MonitorBound`, `MonitorBound -> NodeStarted`; skipped or backward phases return `InvalidLaunchPhase`). Only `DispatchState::Prepared` can launch. `reopen_unstarted_tx` succeeds **only** when the child session is `SessionStatus::Created` with zero executions and has not reached `NodeStarted`.
  - Outbox head-of-line: per `(task_id, destination)` ordered by `(created_at, seq)`, an earlier `Pending`, `Delivering`, `RetryableFailure`, or `Uncertain` event blocks later events for that `(task_id, destination)` while unrelated destinations/tasks proceed.
  - Fenced delivery: `begin_delivery_tx` increments delivery generation and moves `Pending`/`RetryableFailure` (when `next_retry_at <= now`) -> `Delivering(gen)`; `complete_delivery_tx` requires `Delivering` AND matching `generation`, transitioning to `Delivered` at most once (`DeliveryFence` on mismatch or non-`Delivering`); `fence_stale_delivering_tx` fences expired `Delivering` -> `Uncertain`; `Uncertain` is NEVER auto-retried (requires explicit `reconcile_uncertain_tx`); retry backoff clamped strictly to `clamp_backoff(secs) = secs.clamp(1, 60)`.

### 3.3 Service Lease, Monitor Control, Status Replies & Continuations (`lease.rs`, `monitor.rs`, `status_reply.rs`)

- `ServiceLease { holder, generation, stale_after }`: `acquire_lease` (single holder; takeover strictly when `now > stale_after`, incrementing `generation` by 1; equality `now == stale_after` denied), `renew_lease` and `release_lease` require matching `(holder, generation)` (stale operations change nothing).
- `MonitorDecision::{AwaitingBinding, Proceed, Cancel, Reject}` and `pub fn decide_monitor_poll(cancel_requested: bool, token_matches: bool, bound: bool) -> MonitorDecision`: verify control-token SHA-256 hash BEFORE any heartbeat or state mutation; mismatch returns `Reject` with zero mutations; if `!bound` -> `AwaitingBinding`; else if `cancel_requested` -> `Cancel`; else `Proceed`.
- `ObservationFreshness::{Fresh, Stale, Unavailable}` and `pub fn classify_observation(observed_at: Option<DateTime<Utc>>, now: DateTime<Utc>) -> ObservationFreshness`: `None` or future timestamp -> `Unavailable`; `age <= 300s` -> `Fresh`; `age > 300s` -> `Stale`.
- Status replies & continuations: principal-scoped visibility filtering, bounded `<= 20` recent tasks, optional task filter, deterministic SHA-256 event/continuation IDs for idempotent retries, provider cursor persistence, clarification continuation queue, and optimistic `reopen_capacity_wait`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Format EVERY persisted SQLite timestamp with `YYYY-MM-DDTHH:MM:SSZ` (zero fractional seconds, always `Z`) so SQL `<=` / `>` comparisons match exact UTC ordering.
  - Check `launch_phase` for **exact adjacency** (`next_rank == cur_rank + 1`), not merely `next_rank > cur_rank` (explicitly noted in `p4-specialist-surface-observe.md` Lean Traceability).
  - Never allow `takeover_lease` when `now == stale_after` (strictly `now > stale_after` per `SpecialistStore.lean:167`).
  - Hash control tokens with `ring::digest::SHA256` before storing/comparing; never include raw control tokens in `SpecialistError` messages or outbox payloads.
- **Test cases (`crates/core/noko-specialist/tests/{router,store_dispatch,delivery_lease_status}.rs`, input -> expected)**:
  - Router (`tests/router.rs`): `Status`/`Cancel` -> `Status`; eligible `Status` alone -> `Status` and eligible `Status + Clarify` -> `Status`; eligible `Status + Claim` -> `RoutingClarification`; ineligible `Status`/`Claim` decisions ignored; duplicate/shuffled inputs (proptest permutation invariance); priority order + unlisted + lexicographic tie-break; 512 Unicode scalar truncation on multibyte CJK/emoji without panicking.
  - Store & shared TX (`tests/store_dispatch.rs`): optimistic version increment and stale-version zero-mutation; active-state capacity enforcement under concurrent contenders; request replay idempotence vs conflict; `reserve_dispatch_tx` commit persists both dispatch and child `Created` snapshot, while caller rollback leaves neither in `runtime-message-log.sqlite`.
  - Launch & reopen (`tests/store_dispatch.rs`): adjacent phase transitions succeed; skipped (`Preflighted -> MonitorBound`) and backward transitions rejected; non-`Prepared` cannot relaunch; `reopen_unstarted` succeeds only for `Created` child with 0 executions and pre-`NodeStarted`, fails otherwise.
  - Delivery (`tests/delivery_lease_status.rs`): head-of-line blocks later events on same `(task_id, destination)` without blocking other destinations; generation mismatch returns `DeliveryFence`; repeated completion fails once `Delivered`; stale `Delivering` -> `Uncertain` is never auto-retried until explicit reconciliation; backoff clamped to `[1, 60]`.
  - Lease, monitor, status (`tests/delivery_lease_status.rs`): takeover denied at `now == stale_after` and succeeds with `generation + 1` at `now > stale_after`; stale renew/release no-op; authenticated unbound monitor poll (`bound == false`) returns `AwaitingBinding` for BOTH `cancel_requested == false` and `cancel_requested == true`; authenticated bound monitor poll (`bound == true`) returns `Cancel` iff `cancel_requested` else `Proceed`; mismatched monitor token returns `Reject` with zero DB mutation; `300s` boundary (`300s -> Fresh`, `301s -> Stale`, `None -> Unavailable`); principal isolation & `<= 20` limit; deterministic IDs on status/clarification retries; optimistic `reopen_capacity_wait`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-specialist --all-targets --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-specialist -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-specialist --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-specialist --locked`

### Completion Criteria

- [x] Router, relational store, adjacent launch-phase fencing, shared-TX `reserve_dispatch`, head-of-line fenced outbox, lease, monitor, and status/continuation modules implemented matching `SpecialistStore.lean`
- [x] Shared-DB transaction commit and rollback tests with `noko-store-sqlite` pass
- [x] All router, store, dispatch, delivery, lease, monitor, and status tests pass; every `.rs` file `< 1000` lines, `unsafe_code = "forbid"`, zero `std::env` in `src/`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §10.1), `impl-plans/active/p4-specialist-surface-observe.md` (TASK-001–003), and `formal/NokoSpec/Core/SpecialistStore.lean`.
- Aligned for `IMPL-04B-CONT` Wave 1 parallel dispatch (`dependsOn: []`, `p4b-03` landed at HEAD `9fc83db`) with explicit `Status + Clarify` and `AwaitingBinding` test assertions (`IMPL-04B-CONT-DESREV-04`, `IMPL-04B-CONT-DESREV-05`).

### Session: 2026-11-29 (Step 6 Implementation)
- Implemented specialist routing, shared SQLite store and dispatch, fenced delivery, lease, monitor controls, and status/continuation APIs.
- Scoped check, format, and clippy passed; nextest passed 22 tests. Monitor polling derives binding and cancellation from the dispatch and task. Independent review and workflow finalization remain downstream.
- Caller-owned transaction operations must propagate errors so the enclosing transaction rolls back.

### Session: 2026-11-29 (Adversarial Review Revisions)
- P4B07-ADV-01: Enforced child-session uniqueness and rejected existing dispatch or snapshot identities before reservation; regression tests preserve running execution history.
- P4B07-ADV-02: Reopening revokes the previous monitor and permits a fresh binding, including when the monitor table is absent.
- Scoped check, format, clippy, and nextest passed on the revised source; 25 tests passed. Independent review of these corrections remains downstream.
