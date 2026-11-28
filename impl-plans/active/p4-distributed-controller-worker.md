# Distributed Controller and Worker Implementation Plan

**Status**: Ready  
**Design Reference**: [Workflow runner §9](../../design-docs/specs/design-workflow-runner.md#9-distributed-controller-queued-dispatcher-and-confined-worker-noko-distributed), §5.2; [decisions D12, D16–D21](../../design-docs/specs/decisions.md)  
**Created / Last Updated**: 2026-11-28

## Scope and dependencies

Implement `noko-distributed` controller, dispatcher, and worker against workflow, session/store, plugin and runner contracts. Depends on the corresponding Phase 4 plans; production code and workspace wiring are deferred to that wave. Formal traceability: `formal/NokoSpec/Core/DistributedLeaseFence.lean` for fencing, terminal absorption and replay; connect its properties to the controller tests. W5-DES-01 and W5-DES-02 below are binding, not optional hardening.

## Modules and contracts

These signatures specify interface shape; prerequisite plans own shared domain types and errors. Function bodies are intentionally omitted.

### `crates/noko-distributed/src/model.rs`, `store.rs`, `artifact.rs`

```rust
pub enum JobStatus { Queued, Leased, Succeeded, Failed, Cancelled, Lost }
pub struct Lease { pub worker_id: WorkerId, pub incarnation: IncarnationId,
    pub token: LeaseToken, pub expires_at: Timestamp }
pub struct Job { pub id: JobId, pub status: JobStatus, pub lease: Option<Lease>,
    pub result: Option<JobResult>, pub stopped_at: Option<Timestamp> }
pub trait StoreLock: Send + Sync {
    async fn lock(&self, token: &LockToken) -> Result<StoreGuard>;
}
pub trait ArtifactStore: Send + Sync {
    async fn materialize_authorized(&self, artifacts: &[ValidatedArtifact]) -> Result<()>;
}
pub fn decide_complete(job: &Job, result: &JobResult) -> Result<CompletionDecision>;
```

- `<file>` is canonical sorted-key JSON, version 1. Under cross-process re-entrant `<file>.lock` `flock`, atomically persist via mode `0600` temporary file, `fsync`, then rename. `<file>.history/<digest>` archives terminal jobs while keeping newest 16 eligible terminal jobs inline; never archive a cancelled claimed job until `stopped_at` exists. `<file>.artifacts/<sha256>` is a `0700` no-follow directory.
- Before materializing *any* file or mutating the snapshot, authorize the whole result: successful typed `NodeRequest` artifacts exactly match the unique safe requested exports, failed or untyped jobs have zero artifacts. Validate outcome, encoded result limit, count <= 16, aggregate bytes <= 512 KiB, safe paths and computed SHA-256; name by computed digest, not worker text. Any violation is `InvalidJob` with neither artifact nor snapshot mutation.
- Fail closed with `StoreCapacityExceeded`: 10,000 jobs, 32 active, 16 retained terminal, 512 MiB snapshot, 1 GiB archive, 5 MiB job, 1 MiB payload, 1,024 workers and worker capacity `1..=1024`. Never truncate state to satisfy a limit.

### `crates/noko-distributed/src/controller/`

```rust
pub trait JobController: Send + Sync {
    async fn register(&self, worker: WorkerRegistration) -> Result<IncarnationId>;
    async fn renew(&self, credentials: LeaseCredentials, now: Timestamp) -> Result<Lease>;
    async fn append_events(&self, credentials: LeaseCredentials, events: Vec<JobEvent>) -> Result<()>;
    async fn complete(&self, credentials: LeaseCredentials, result: JobResult) -> Result<()>;
    async fn acknowledge_stopped(&self, credentials: LeaseCredentials, now: Timestamp) -> Result<()>;
    async fn proves_cancellation_stopped(&self, session: &SessionId, now: Timestamp,
        remote_steps: &RemoteSteps, tree: &dyn SessionTreeReader) -> Result<bool>;
}
pub trait SessionTreeReader: Send + Sync {
    async fn nested_child_session_ids(&self, session: &SessionId) -> Result<Vec<SessionId>>;
    async fn load_strict_read_only(&self, session: &SessionId) -> Result<SessionSnapshot>;
}
```

- `Queued -> Leased | Cancelled`; unclaimed queued cancellation needs no acknowledgment. `Leased -> Succeeded | Failed | Cancelled | Lost`. All terminal statuses absorb transitions; acknowledgement only stamps `stopped_at` on Cancelled. Registration mints a fresh incarnation and marks that worker's prior leases Lost.
- Renew, append and first Complete require current incarnation, active non-expired Leased status after expiry processing, and matching `(worker_id, incarnation, token)`; reject stale worker or lease. Complete replay first validates current incarnation and original credentials, including archived lookup: identical persisted `JobResult` is idempotent even after expiry/archive; divergence is `ConflictingResult`. Only an absent result requires an active lease.
- AcknowledgeStopped requires current incarnation and matching original credentials on an unarchived Cancelled job, but accepts an expired lease timestamp; archived or mismatched claims are `StaleLease`, stale incarnation is `StaleWorker`, repeated acknowledgment is idempotent.
- Append at most 16 events of at most 16 KiB each, enforcing contiguous sequences. Identical replay is idempotent, divergent replay yields `ConflictingJob`; retain trailing 128 while preserving exact total `event_count`.
- W5-DES-01: cycle-safe traversal from the session over durable nested reservations using both `SessionTreeReader` methods. For each visited snapshot, derive `expected_jobs` as `<session_id>/<execution_id>` for non-imported, non-skipped executions whose step appears in `remote_steps[workflow_id]`. Empty placement mapping produces no expected jobs. Expire overdue leases; `owned_jobs` contains every controller job with a visited session prefix. Return true iff every expected ID exists in owned jobs AND every owned job is Succeeded, Failed, or Cancelled with no lease or a `stopped_at`. Lost, Queued, Leased, missing descendants, and claimed unacknowledged Cancelled jobs prevent proof. Unreadable tree, snapshot or controller state fails closed.

### `crates/noko-distributed/src/dispatch/`, `worker/`

```rust
pub struct QueuedNodeExecutor { pub controller: Arc<dyn JobController> }
pub struct WorkerExecutor { pub allowed_plugins: BTreeSet<PluginId>,
    pub resolver: Option<Arc<dyn PluginResolver>>, pub root: PinnedRoot }
pub struct WorkerLoop { pub executor: WorkerExecutor, pub controller: Arc<dyn JobController> }
impl QueuedNodeExecutor { pub async fn execute(&self, request: NodeRequest) -> Result<NodeResult>; }
impl WorkerExecutor { pub async fn execute(&self, job: JobRequest) -> Result<JobResult>; }
impl WorkerLoop { pub async fn run(&self, cancel: CancellationToken) -> Result<()>; }
```

- Dispatcher requires a future deadline (default 300 seconds), validates exports before attach, polls at 100 ms, and emits `riela-worker` assignment, event-gap, relayed-event and artifact events. Cancel with attachment token on any error. On caller cancellation wait up to 20 seconds outside the cancelled token for stop-proof, otherwise return `remote cancellation has no proven worker stop`.
- `PinnedRoot` confines traversal using `O_NOFOLLOW`; reject symlinks and lexical escapes with `PolicyBlocked`. W5-DES-02: operator-controlled `allowed_plugins` defaults empty. Normalize `vemna/` and `riela/` aliases to `noko/` for both built-in and manifest-backed plugins before checking. Require a configured resolver, explicit allowlist membership and absence from privileged denylist (`noko/git-commit`, `noko/git-push`, `noko/workflow-create-register-run`). Any denial returns `PolicyBlocked` with zero resolver calls; payloads cannot grant or expand worker permissions. Reject output containing `runtime_finalization_token` with `PolicyBlocked`.
- Loop registers, claims, renews at lease / 3, batches <= 16 events, immediately cancels on stale lease, completes and acknowledges cancellation stop at most once. Keep authority checks in the controller even when the worker checks locally.

## Tasks and status

| Task | Deliverable | Depends on | Status |
|---|---|---|---|
| D1 | Models, cross-process lock, atomic snapshot, archive and artifacts | Session/workflow contracts | NOT_STARTED |
| D2 | Controller transition, fencing, event and replay gates | D1 | NOT_STARTED |
| D3 | Descendant cancellation stop-proof | D2, session tree reader | NOT_STARTED |
| D4 | Dispatcher and confined worker policy | D2, runner/plugin contracts | NOT_STARTED |
| D5 | Two-process tests and formal traceability | D1–D4 | NOT_STARTED |

## Test matrix and pitfalls

| Area | Required cases |
|---|---|
| Persistence | Two processes contend for lock and preserve updates; reentrant guard; crash around temp/fsync/rename; canonical JSON; 0600/0700 and symlink rejection; archive eligibility and every capacity boundary. |
| Artifacts | Exact exports, missing/extra/duplicate/unsafe paths, count/size/digest violations, failed and untyped results; assert no files or snapshot mutation on every rejection. |
| Fencing | All transitions and absorbing terminal states; re-register makes old leases Lost; stale incarnation/token, expiry, identical and conflicting Complete replay including archived result; expired Cancelled acknowledgment accepted, archive and stale incarnation rejected. |
| Events | Batch and size boundaries, gaps, identical and divergent replay, trailing retention with exact total count. |
| Stop-proof | Missing expected parent/descendant job, cycles, unreadable tree/store, skipped/imported executions, empty mapping, extra owned job, each status including Lost and unacknowledged cancellation, unclaimed queued cancellation, expiry and acknowledgment. |
| Worker | Empty allowlist, aliases, both plugin kinds, each privileged ID, absent resolver, request attempting elevation, finalization token, zero resolver calls on denial, path escape/symlink, renewal failure and cancellation; two-process controller/worker end-to-end including event and artifact delivery. |
| Dispatcher | Future/deadline boundaries, export validation before attach, polling/events, cancel-on-error, unmasked 20-second stop-proof success and failure. |

Avoid conflating live lease checks with completion replay or stop acknowledgment. Never infer stop from a missing job or from Lost. Validate the entire artifact set before the first write.

## Completion criteria and verification for Phase 4 implementation

- [ ] D1–D5 implemented with matrix tests, including actual two-process execution and W5-DES-01/02 regressions.
- [ ] `DistributedLeaseFence.lean` properties mapped to controller tests; store and worker confinement invariants verified.
- [ ] Run `CARGO_TERM_QUIET=true cargo test -p noko-distributed` and `CARGO_TERM_QUIET=true cargo clippy -p noko-distributed --all-targets -- -D warnings` after the crate exists.

## Progress Log

### 2026-11-28
Plan authored; implementation and runtime test execution belong to the subsequent Phase 4 wave.
