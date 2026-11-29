# IMPL-04B Wave 3: Read-Only Session Observability (noko-observe)

**Plan ID**: `p4b-05-noko-observe`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p4-specialist-surface-observe.md` (TASK-004, TASK-006 observe portion)
**Depends On**: `p4b-02-noko-session-contracts`
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §10.2); `design-docs/specs/decisions.md` (`D12`, `D15`, `D19`, `D21`)

---

## 1. Intent, Context, and Ownership

Implement `crates/core/noko-observe` as a **strictly read-only, SQLite-free** session observability crate consuming `noko-session::SnapshotLoader` (including `list_child_snapshots` from `p4b-02`) and `noko-loop` types:

1. `ProgressDigest` projection from `SessionSnapshot` (status, failure kind, current step/stage, new execution count, effective step budget, gate visit counts, latest backend event age, active backend).
2. Cycle-safe session `rollup` tree with deterministic child ordering `(created_at, session_id)`, visited-set cycle/duplicate cutting, conditional truncation metadata (`include_children == true` only), and sound `is_terminal_node` (never treating truncated trees as proven terminal).
3. Deterministic backend activity classifier (`Active`, `Quiet`, `StalledSuspect`, `Unknown`) with `30_000 ms` active / `180_000 ms` stalled defaults, correlated-artifact double-condition gating for `StalledSuspect`, and duplicate-rejecting `ProbeRegistry`.

### Write Ownership

- **writePaths**: `crates/core/noko-observe/src`, `crates/core/noko-observe/tests`, `impl-plans/active/p4b-05-noko-observe.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, or add any SQLite crate (`noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`) to `crates/core/noko-observe`.
- Do NOT mutate snapshots or perform filesystem/network writes in `noko-observe`.
- Do NOT use `unsafe`, `std::env` in `src/`, or `"gateway"` in diagnostics; keep every `.rs` file `< 1000` lines.

---

## 2. Repository Patterns to Follow

- `SnapshotLoader` (`load_snapshot`, `list_child_snapshots`): `crates/core/noko-session/src/store.rs:SnapshotLoader`.
- `SessionSnapshot`, `StepExecution`, `SessionStatus`, `ExecutionStatus`, `FailureKind`: `crates/core/noko-session/src/model.rs`.
- `Clock` / `InstantUtc`: `crates/foundation/noko-clock/src/lib.rs:Clock`.
- Umbrella specification: `impl-plans/active/p4-specialist-surface-observe.md` (TASK-004).

---

## 3. Deliverables and Contracts

Organize under `crates/core/noko-observe/src/` (`lib.rs`, `error.rs`, `digest.rs`, `rollup.rs`, `activity.rs`), re-exporting public types at crate root:

### 3.1 Progress Digest (`digest.rs`)

```rust
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProgressDigest {
    pub session_id: SessionId,
    pub parent_session_id: Option<SessionId>,
    pub workflow_id: WorkflowId,
    pub status: SessionStatus,
    pub previous_status: Option<SessionStatus>,
    pub failure_kind: Option<FailureKind>,
    pub current_step: Option<String>,
    pub current_stage: Option<String>,
    pub new_execution_count: usize,
    pub effective_step_budget: Option<usize>,
    pub gate_visit_counts: BTreeMap<String, usize>,
    pub latest_backend_event_age_ms: Option<u64>,
    pub active_backend: Option<String>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}
pub fn summarize_snapshot(snapshot: &SessionSnapshot, now: DateTime<Utc>) -> ProgressDigest;
```

- Count `new_execution_count` strictly over non-imported executions (`exec.imported_from().is_none()`).
- Prefer explicit step-budget diagnostics in `snapshot.metadata` (`effectiveStepBudget` / `stepBudget.limit`) when present.
- Derive `gate_visit_counts` from persisted convergence counts in `snapshot.metadata` (`gateVisitCounts` / `convergence.gates`) or by grouping gate-tagged executions deterministically.
- Select `latest_backend_event_age_ms` from the latest observed backend event timestamp (saturating future timestamps deterministically to `0` or `None` consistently — document and pin in tests) and select `active_backend` from the last running execution's `backend` (falling back to the latest non-empty `backend` when running).

### 3.2 Cycle-Safe Session Rollup (`rollup.rs`)

```rust
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RollupNode {
    pub digest: ProgressDigest,
    pub children: Vec<RollupNode>,
    pub truncated_children: bool,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RollupView {
    pub root: RollupNode,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub truncated: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub snapshot_limit: Option<usize>,
}
pub fn rollup(
    loader: &dyn SnapshotLoader,
    root: &SessionId,
    include_children: bool,
    limit: usize,
    now: DateTime<Utc>,
) -> Result<RollupView, ObserveError>;
pub fn is_terminal_node(node: &RollupNode) -> bool;
```

- Reject `limit == 0` with `ObserveError::InvalidLimit`.
- Maintain a `visited: BTreeSet<SessionId>` across the entire traversal so cyclic or duplicate parent/child references visit each session at most once.
- When `include_children == false`: load only `root`, set `truncated = None`, `snapshot_limit = None`, `root.truncated_children = false`.
- When `include_children == true`: BFS/DFS over `loader.list_child_snapshots(&id)` sorted by `(created_at, session_id)` up to total loaded snapshots `<= limit`; if any unvisited child exists beyond `limit`, set `view.truncated = Some(true)` and `node.truncated_children = true` on affected parents (otherwise `truncated = Some(false)`), and set `snapshot_limit = Some(limit)`.
- `is_terminal_node(node)`: returns `true` **if and only if** `node.digest.status.is_terminal()`, `!node.truncated_children`, AND `node.children.iter().all(is_terminal_node)`. A truncated subtree MUST return `false` (never falsely claiming omitted descendants are terminal).

### 3.3 Backend Activity Classifier & Probe Registry (`activity.rs`)

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ActivityVerdict { Active, Quiet, StalledSuspect, Unknown }

pub struct ActivityThresholds { pub active_ms: u64, pub stalled_ms: u64 } // defaults: 30_000, 180_000
pub struct ActivityEvidence {
    pub observed_at: Option<DateTime<Utc>>,
    pub correlated_artifact_stale: Option<bool>,
    pub ambiguous_correlation: bool,
    pub detail: Option<String>,
}
pub struct ActivityInput {
    pub now: DateTime<Utc>,
    pub last_event_at: Option<DateTime<Utc>>,
    pub requires_correlated_artifact: bool,
    pub probe_evidence: Option<ActivityEvidence>,
    pub thresholds: ActivityThresholds,
}
pub trait Probe: Send + Sync {
    fn backend(&self) -> &str;
    fn assess(&self, input: &ProbeInput) -> Result<ActivityEvidence, ProbeError>;
}
pub struct ProbeRegistry { /* BTreeMap<String, Arc<dyn Probe>> */ }
impl ProbeRegistry {
    pub fn register(&mut self, probe: Arc<dyn Probe>) -> Result<(), ObserveError>;
    pub fn assess(&self, backend: &str, input: &ProbeInput) -> Result<ActivityEvidence, ObserveError>;
}
pub fn classify_activity(input: &ActivityInput) -> ActivityVerdict;
```

- Classification rules:
  - Missing `last_event_at` (and no probe `observed_at`) OR `ambiguous_correlation == true` -> `ActivityVerdict::Unknown`.
  - Future timestamp (`observed_at > now`) -> handled deterministically as `ActivityVerdict::Unknown` (never underflows `u64`).
  - Compute `age_ms` using the most recent valid evidence timestamp (`max(last_event_at, probe.observed_at)`):
    - `age_ms <= thresholds.active_ms` -> `ActivityVerdict::Active`.
    - `age_ms < thresholds.stalled_ms` -> `ActivityVerdict::Quiet`.
    - `age_ms >= thresholds.stalled_ms`:
      - If `requires_correlated_artifact`: returns `ActivityVerdict::StalledSuspect` **iff** `probe_evidence.correlated_artifact_stale == Some(true)`; if `Some(false)` returns `ActivityVerdict::Quiet` (artifact still active); if `None` (missing probe or uncorroborated) returns `ActivityVerdict::Unknown`.
      - Otherwise (`!requires_correlated_artifact`): returns `ActivityVerdict::StalledSuspect`.
- `ProbeRegistry::register` rejects empty backend names and duplicate registrations with `ObserveError::DuplicateProbe`. `assess` returns typed `Unknown`-mappable error on missing probe or probe failure.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT treat `truncated_children == true` as terminal in `is_terminal_node`.
  - Do NOT emit `truncated` or `snapshotLimit` when `include_children == false`.
  - Do NOT panic or wrap on future timestamps (`observed_at > now`).
  - Do NOT silently overwrite duplicate probes in `ProbeRegistry::register`.
- **Test cases (`crates/core/noko-observe/tests/observe.rs`, input -> expected)**:
  - Digest: excludes imported executions from `new_execution_count`, prefers metadata step budget, aggregates gate visit counts, selects active running backend deterministically.
  - Rollup: children sorted by `(created_at, session_id)`; cycle (`A -> B -> A`) and diamond/duplicate references visit each session once without infinite recursion; `include_children = false` sets `truncated: None, snapshot_limit: None`; `include_children = true` with `limit = 2` on 3-node tree sets `truncated: Some(true)` and `is_terminal_node == false` even when root and first child are `Completed`; untruncated all-terminal tree yields `is_terminal_node == true`; any running descendant yields `is_terminal_node == false`.
  - Activity: exact boundary checks at `29_999 ms`, `30_000 ms` (`Active`), `30_001 ms`, `179_999 ms` (`Quiet`), `180_000 ms` (`StalledSuspect` when uncorrelated or correlated stale `Some(true)`); correlated backend with `Some(false)` -> `Quiet`; correlated backend with `None` or `ambiguous_correlation: true` -> `Unknown`; missing and future timestamps -> `Unknown`.
  - `ProbeRegistry`: rejects duplicate backend registration; missing/failing probe returns typed error without panicking.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-observe --all-targets --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-observe -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-observe --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-observe --locked`
- `CARGO_TERM_QUIET=true cargo tree --locked --all-features -p noko-observe -e normal` -> confirms zero `noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`.

### Completion Criteria

- [x] `ProgressDigest`, cycle-safe `rollup` + `is_terminal_node`, and `classify_activity` + `ProbeRegistry` implemented
- [x] Zero SQLite / `libsqlite3-sys` dependency in `noko-observe` normal tree
- [x] All digest, rollup, cycle, truncation, threshold, and probe tests pass; every `.rs` file `< 1000` lines; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §10.2) and `impl-plans/active/p4-specialist-surface-observe.md` (TASK-004).
- Pending Wave 3 execution after `p4b-02-noko-session-contracts`.

### Session: 2026-11-29 (Step 6 Implementation)
- Implemented read-only progress digests, cycle-safe bounded rollups, activity classification, and probe registry.
- All five scoped verification commands passed; nextest ran 5 tests with 0 failures. Normal dependencies contain no SQLite crates; every crate Rust file is below 1000 lines.
- Formal test-integrity and adversarial reviews remain downstream. The pre-existing unused `noko-loop` manifest dependency warning remains outside this plan’s write scope.
