# Phase 4 Specialist, Surface, and Observability Implementation Plan

**Status**: Ready
**Design Reference**: `design-docs/specs/design-workflow-runner.md` §2, §10–13; `design-docs/specs/decisions.md` D12, D16, D19–D21
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

## Scope and Dependencies

Implement `noko-specialist`, `noko-observe`, and `noko-surface` after the session/store and loop contracts in `p4-session-store.md` and `p4-loop-convergence.md` are available. Specialist uses the shared runtime database and caller transaction; observe consumes `noko-session::SnapshotLoader` and `noko-loop`, with no SQLite dependency; surface has zero `noko-*` dependencies. The CLI, GraphQL, web and library implementations and their parity enumerators belong to later surface phases. No Rust implementation is supplied by this plan.

Read-only coverage references: `vemna/internal/{specialist,observe,surface}/`, `vemna/impl-plans/active/p4-core-{specialist-store,surface-observe}.md`, and corresponding Riela sources. Preserve supported functionality while fixing upstream defects per D21. Exclude kaiba, monja, Swift migration bookkeeping, and standalone Apple commands as workflow plugins (D16). D12 forbids gateway terminology in user-facing surfaces; D20 uses plugin throughout, retaining legacy wire aliases only at deserialization boundaries.

## Module and Task Status

| Task | Deliverables | Depends on | Parallelizable | Status |
|---|---|---|---|---|
| 001 | `noko-specialist/src/{model,router}.rs` | session models | Yes | Not started |
| 002 | `noko-specialist/src/{store,dispatch,delivery}.rs` | 001, session/store | No | Not started |
| 003 | `noko-specialist/src/{lease,monitor,status_reply}.rs` | 002 | No | Not started |
| 004 | `noko-observe/src/{digest,rollup,activity}.rs` | session, loop | Yes | Not started |
| 005 | `noko-surface/src/{catalog,parity}.rs` | None | Yes | Not started |
| 006 | crate integration and boundary tests | 001–005 | No | Not started |

Paths below are crate-relative under the workspace layout selected by the implementation wave; signatures are contract sketches using the session/store types, not function bodies. Resolve concrete imports and lifetimes against those plans without introducing a dependency cycle.

## TASK-001: Specialist Models and Pure Routing

```rust
pub enum Route { Work, Status, Cancel }
pub enum DecisionKind { Status, Claim, Clarify, Decline }
pub struct SpecialistDecision { pub specialist_id: String, pub kind: DecisionKind, pub reason: String }
pub enum RoutingOutcome { Status, RoutingClarification, NewWork(String), NeedsClarification, Unclaimed }
pub fn settle(route: Route, decisions: &[SpecialistDecision], eligible_ids: &[String], priority: &[String]) -> RoutingOutcome;
```

Status and Cancel routes always return Status. For Work, discard ineligible decisions; deduplicate and sort claimants. Eligible Status plus Claim yields RoutingClarification; Status alone yields Status. Otherwise select the earliest priority claimant, unlisted last, lexicographic ID as tie-break; no claim yields NeedsClarification if any eligible clarification exists, else Unclaimed. Truncate stored/displayed reasons at 512 Unicode codepoints, never bytes. Duplicate IDs and arbitrary input order cannot alter settlement.

## TASK-002: Relational Store, Dispatch and Delivery

```rust
pub enum TaskState { Queued, Running, NeedsClarification, CancelRequested, Completed, Failed, Cancelled }
pub enum SpecialistError { TaskVersionConflict, CapacityExceeded, InvalidTransition, DeliveryFence, Store(String) }
pub enum LaunchPhase { Preflighted, LaunchAuthorized, MonitorBound, NodeStarted }
pub enum DispatchState { Prepared, Running, Completed, RecoveryRequired }
pub enum DeliveryState { Pending, Delivering, Delivered, RetryableFailure, PermanentFailure, Uncertain }
pub struct Task { pub id: String, pub owner: Option<String>, pub state: TaskState, pub version: u64 }
pub struct DeliveryReceipt { pub event_id: String, pub destination: String, pub generation: u64, pub state: DeliveryState }
pub trait SpecialistStore {
    fn claim(&self, task_id: &str, expected_version: u64, owner: &str, capacity: usize) -> Result<Task, SpecialistError>;
    fn transition(&self, task_id: &str, expected_version: u64, next: TaskState) -> Result<Task, SpecialistError>;
    fn reserve_dispatch(&self, tx: &mut RuntimeTx<'_>, task_id: &str, expected_version: u64, child: &SessionSnapshot) -> Result<Dispatch, SpecialistError>;
    fn complete_delivery(&self, event_id: &str, destination: &str, generation: u64) -> Result<DeliveryReceipt, SpecialistError>;
}
```

`RuntimeTx`, `SessionSnapshot`, and `Dispatch` denote shared contracts/types to be resolved during implementation. Store at `<root>/runtime-message-log.sqlite`; serialize all persisted times as whole-second UTC `YYYY-MM-DDTHH:MM:SSZ` for lexicographic SQL comparisons. Implement schema, codecs, request intake, nested-key and event hashes, claims, transitions, reconciliation, tracker/progress projections, dispatch and outbox in these modules or private submodules. Preserve deterministic deduplication and reject conflicting replays. Each task mutation increments version exactly once; compare expected version and perform mutation and outbox writes in one transaction; stale version returns `TaskVersionConflict` with no changes. Count Queued, Running, NeedsClarification and CancelRequested against owner capacity atomically.

ReserveDispatch inserts dispatch and child Created snapshot together through `RuntimeTx::save_snapshot_tx`; rollback leaves neither. Strictly advance one phase at a time: Preflighted → LaunchAuthorized → MonitorBound → NodeStarted. Only Prepared can launch; `reopen_unstarted` requires a Created child with zero executions and no node start. Recovery must not guess whether an already launched child ran.

Select outbox head per `(task_id, destination)`; an earlier undelivered event blocks later ones. Begin delivery fences with a new generation; completion requires the matching generation and Delivering state and records Delivered at most once per `(event_id, destination)`. Fence expired Delivering receipts to Uncertain; never automatically retry Uncertain. Clamp retry backoff to 1–60 seconds. Explicit reconciliation is required for uncertainty. Keep task, event, receipt and generation updates atomic; avoid nested transactions when caller supplies `RuntimeTx`.

## TASK-003: Lease, Monitor, Status and Continuations

```rust
pub struct ServiceLease { pub holder: String, pub generation: u64, pub stale_after: Timestamp }
pub enum MonitorDecision { AwaitingBinding, Proceed, Cancel, Reject }
pub enum ObservationFreshness { Fresh, Stale, Unavailable }
pub fn decide_monitor_poll(cancel_requested: bool, token_matches: bool, bound: bool) -> MonitorDecision;
pub fn classify_observation(observed_at: Option<Timestamp>, now: Timestamp) -> ObservationFreshness;
pub trait SupervisorControl {
    fn acquire_lease(&self, holder: &str, now: Timestamp) -> Result<Option<ServiceLease>, SpecialistError>;
    fn renew_lease(&self, lease: &ServiceLease, now: Timestamp) -> Result<Option<ServiceLease>, SpecialistError>;
    fn release_lease(&self, lease: &ServiceLease) -> Result<(), SpecialistError>;
    fn reopen_unstarted(&self, dispatch_id: &str) -> Result<Dispatch, SpecialistError>;
    fn enqueue_status_reply(&self, request: &Request) -> Result<OutboxEvent, SpecialistError>;
    fn continue_clarification(&self, request: &Request) -> Result<Option<Continuation>, SpecialistError>;
    fn reopen_capacity_wait(&self, task_id: &str, expected_version: u64) -> Result<Task, SpecialistError>;
}
```

Only one lease holder per generation; takeover strictly after `stale_after` advances generation. Renew and release require matching holder and generation; stale operations change nothing. Authenticate monitor token hashes before any heartbeat or state change; mismatches reject without mutation. Once authenticated and bound, Cancel iff task is CancelRequested, otherwise Proceed; unbound monitors await binding. Status observations use the 300-second freshness boundary and Unavailable for missing evidence; pin its inclusive boundary to the upstream contract in tests. Status queries respect principal visibility, return at most 20 recent tasks and support task filtering. Derive stable status/control event and clarification continuation IDs from canonical request inputs; retries deduplicate, and capacity-wait reopening uses optimistic versioning. Persist provider cursors and support tracker observations, uncertainty, clarification continuation queues and recovery without leaking control tokens.

## TASK-004: Read-Only Observability

```rust
pub struct ProgressDigest {
    pub status: SessionStatus, pub failure_kind: Option<FailureKind>,
    pub current_step: Option<String>, pub current_stage: Option<String>,
    pub new_execution_count: usize, pub effective_step_budget: Option<usize>,
    pub gate_visit_counts: BTreeMap<String, usize>, pub latest_backend_event_age_ms: Option<u64>,
    pub active_backend: Option<String>,
}
pub struct RollupNode { pub digest: ProgressDigest, pub children: Vec<RollupNode> }
pub struct RollupView { pub root: RollupNode, pub truncated: Option<bool>, pub snapshot_limit: Option<usize> }
pub enum ActivityVerdict { Active, Quiet, StalledSuspect, Unknown }
pub trait Probe: Send + Sync { fn backend(&self) -> &str; fn assess(&self, input: &ProbeInput) -> Result<ActivityEvidence, ProbeError>; }
pub struct ProbeRegistry { /* one probe per backend */ }
pub fn rollup(loader: &dyn SnapshotLoader, root: &str, include_children: bool, limit: usize) -> Result<RollupView, ObserveError>;
pub fn is_terminal_node(node: &RollupNode) -> bool;
pub fn classify_activity(input: &ActivityInput) -> ActivityVerdict;
```

Use `SnapshotLoader` from `noko-session`, never SQLite types. Include previous status, identities, timestamps and backend evidence in the concrete view as needed by upstream clients. Digest counts new executions, prefers step-budget diagnostics, derives gate visits from convergence counts or grouped gates, and selects latest backend event and last running backend deterministically. Build children by parent ID ordered `(created_at, session_id)`; maintain a visited set so cyclic/duplicate references visit each session at most once. Only include truncation metadata when children were requested. A node is terminal iff its own session and every descendant are terminal; truncation must not be represented as proof that omitted descendants are terminal. Classify with 30,000 ms active and 180,000 ms stalled defaults, handling missing and future evidence deterministically. StalledSuspect requires the correlated-artifact double condition when the backend requires it; missing probe, probe failure, or ambiguous correlation yields Unknown with evidence. Registry rejects duplicate backend registrations rather than silently selecting one.

## TASK-005: Surface Catalog and Parity

```rust
pub enum SurfaceKind { Cli, GraphQl, WebApi, Library }
pub enum Availability { Implemented, Blocked { evidence: &'static str }, Excluded { reason: &'static str } }
pub struct Operation { pub id: &'static str, pub family: &'static str, pub bindings: &'static [Binding], pub availability: &'static [(SurfaceKind, Availability)] }
pub struct ParityViolation { pub surface: Option<SurfaceKind>, pub subject: String, pub reason: String }
pub fn catalog() -> &'static [Operation];
pub fn invariant_violations(catalog: &[Operation]) -> Vec<ParityViolation>;
pub fn check_surface(surface_kind: SurfaceKind, enumerated_ids: &[&str]) -> Vec<ParityViolation>;
```

Transcribe the supported upstream workflow, session, loop, configuration, console, web, work, bot, remote and ask capability rows into static catalog data with operation IDs, kind, source, availability, CLI paths/options, GraphQL root/field, web method/path, library entry points and applicable skill bindings. Preserve deterministic catalog and GraphQL order; replace legacy names and omit excluded capabilities. Include `noko plugin install`, `noko plugin uninstall`, `noko plugin update`, `noko plugin link`, `noko plugin unlink`, `noko plugin enable`, `noko plugin disable`, `noko plugin list`, `noko plugin config-dir`, `noko plugin action`, and `noko plugin log`, backed by D20 manifest actions and authorized target binding, not native bundles or node-side discovery.

`invariant_violations` checks unique IDs and surface binding identities, required CLI/GraphQL/Web API/library availability mappings, consistency of implemented bindings and blocked/excluded evidence, and exclusion rules. Reject user-facing gateway and addon leakage in IDs, families, bindings and prose; reject kaiba/monja, migration bookkeeping and Apple workflow plugin rows (U-P4-07). `check_surface` compares implemented catalog IDs and actual enumerated IDs as a bijection, reporting both missing and extra IDs and duplicates deterministically. Phase 6–8 implementations own their enumerator integration tests.

## Test Matrix and Pitfalls

| Area | Required cases and assertions |
|---|---|
| Router | Status/Cancel; eligible Status alone and Status+Claim; empty, duplicate, shuffled and ineligible decisions; priority ties/unlisted; 512 Unicode codepoints; permutation-invariant outcomes. |
| Store | Successful and stale version mutations including unchanged rows/outbox; concurrent capacity contenders; active-state set; request replay conflict; timestamp exact-second comparisons; shared DB transaction commit and injected rollback. |
| Dispatch | Each adjacent phase and skipped/backward phase rejected; only Prepared launch; child Created/zero executions reopen; failures before and after snapshot reservation; crash/recovery cannot double launch. |
| Delivery | Multiple tasks/destinations and head blocking; generation mismatch; repeated completion; stale Delivering → Uncertain and no automatic retry; min/max backoff; explicit reconciliation; parallel delivery races. |
| Lease/monitor | Equality at stale boundary denied, later takeover increments generation; stale holder renew/release no-op; mismatched token never mutates; bound cancellation and non-cancellation, unbound wait. |
| Status | 300-second boundary, absent timestamps, principal isolation and task filter, deterministic IDs on replay, clarification and capacity-wait reopening with stale version. |
| Observe | Digest counts/budget/gates and backend selection; sorted children, cycle and duplicate cuts, omitted-child metadata, truncated terminal uncertainty; threshold boundaries and missing/future evidence, correlated and uncorrelated probes. |
| Surface | Required rows and plugin commands; duplicate IDs/bindings; missing/extra/duplicate enumerations; all exclusion and user-facing leakage variants; order stable; no `noko-*` dependencies. |
| Cross-crate | `noko-observe` has no SQLite dependency; session and specialist share one transaction/database; external surface enumerators exercise `check_surface` in their own phase. |

Pitfalls: avoid byte-slicing Unicode reasons, clock-dependent flaky tests, nested transactions, lexicographically inconsistent timestamps, check-then-write races, retrying uncertain side effects, treating a truncated rollup as complete, and converting legacy serialized aliases into new public names.

## Lean Traceability

`formal/NokoSpec/Core/SpecialistStore.lean` models settlement, optimistic versions, capacity, launch rank, non-Prepared relaunch, head-of-line blocking, delivery fences, backoff, lease takeover and stale operations, and monitor token rejection. Its named theorems include `settle_perm_invariant`, `optimistic_version_increments_and_stale_fails`, `owner_capacity_preserved`, `non_prepared_never_relaunched`, `hol_blocks_later_while_earlier_undelivered`, `fenced_delivery_at_most_once_and_no_uncertain_retry`, and `service_lease_takeover_strict_generation`. The model's increasing launch rank alone does not prove adjacent-only phase advancement; transaction atomicity, full priority/eligibility permutations, observation and surface parity need the implementation tests above. Maintain model-to-test vectors and extend proofs when the model or contract changes; do not claim these unmodeled properties are proved.

## Verification for the Implementation Wave

Run from the repository root after the corresponding crates and workspace exist:

```sh
CARGO_TERM_QUIET=true cargo test -p noko-specialist
CARGO_TERM_QUIET=true cargo test -p noko-observe
CARGO_TERM_QUIET=true cargo test -p noko-surface
CARGO_TERM_QUIET=true cargo tree -p noko-observe -e normal
CARGO_TERM_QUIET=true cargo tree -p noko-surface -e normal
CARGO_TERM_QUIET=true cargo clippy -p noko-specialist -p noko-observe -p noko-surface --all-targets -- -D warnings
cd formal && lake env lean -DwarningAsError=true NokoSpec/Core/SpecialistStore.lean
```

Inspect dependency trees for the stated boundaries and run scoped race/concurrent transaction tests on supported platforms. Phase 4 implementation owns these future commands; they are not claimed as executed by plan authoring.

## Completion Criteria

- [ ] TASK-001–006 implemented with the specified invariants and test matrix passing.
- [ ] Specialist/session transaction rollback, concurrency and recovery regressions pass.
- [ ] Surface exclusions and bijection, observation cycles and classifier boundaries pass.
- [ ] Dependency boundaries, scoped clippy, tests, and relevant Lean traceability verified.
- [ ] Progress log and downstream surface integration handoff updated.

## Progress Log

### Session: 2026-11-28
**Tasks Completed**: Plan authored for Phase 4 implementation.
**Tasks In Progress**: None; implementation has not begun.
**Blockers**: Session/store and loop contracts must be available before dependent implementation tasks.
