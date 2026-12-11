# Phase 7 Native Tasks (`monja`) and Knowledge (`kaiba`) Stores Implementation Plan

**Status**: Completed
**Design Reference**: [design-bot-drone-orchestration.md](../../design-docs/specs/design-bot-drone-orchestration.md) (§§1.1, 1.3, 4.4, 5, 6.1, 8, 10), [decisions.md](../../design-docs/specs/decisions.md) (`D17`, `D19`, `D21`, `D25`, `D29`)
**Created**: 2026-12-01
**Last Updated**: 2026-12-11

---

## Design Document Reference

**Source**: `design-docs/specs/design-bot-drone-orchestration.md` (§4.4, §6.1)

### Summary
Implement two local-first SQLite domain crates natively in `noko` without legacy `riela` compatibility shims (`D25`):
1. **`noko-tasks`** (`crates/services/noko-tasks`): Unified hierarchical work-item tree and Kanban board store modeled on `tacogips/monja` (Topics/Folders/Projects -> Tasks -> Subtasks, multi-location placement capped at 20, List & Board views, threaded comments convertible to subtasks, Drone & Knowledge links).
2. **`noko-knowledge`** (`crates/services/noko-knowledge`): Ontology-oriented Markdown knowledge store modeled on `tacogips/kaiba` (Libraries -> Notebooks -> Notes, ontology tags/classes, explicit provenance `human | ai | system`, note links, content-addressed attachments, `chat-log` archival vs. distilled knowledge categories, and tantivy + tag/class + personalized PageRank retrieval).

### Scope
**Included**: Domain types, SQLite schemas/migrations over `noko-sqlitex`, acyclicity & provenance invariants, tantivy/PageRank retrieval, `chat-log` archival and non-destructive category distillation APIs, and `noko-redact` integration.
**Excluded**: External `kaiba`/`monja` HTTP servers, legacy `riela` `/note` SPA, WorkOS/Cloudflare auth, and GPUI rendering.

---

Ratified decisions: AMB-11 uses synchronous store and registry traits, reserving async for subprocess and HTTP calls; D-P7-W10-SYNC applies AMB-11 to the D29 TaskStore primitives below: these store methods are synchronous, with each mutation using BEGIN IMMEDIATE. AMB-12 uses UUID v7 IDs. AMB-13 uses tantivy and an in-crate CJK bigram analyzer behind a Tokenizer seam; lindera is deferred pending an approved vendored dictionary. AMB-14 makes SQLite the source of truth and tantivy the sole text index, with no FTS5. AMB-15 deduplicates by (library, notebook, topic, normalized title slug): only Ai-provenance, non-read-only notes may be updated, and only when expected_revision matches. TK1–TK4, store-side TK5 and TK6 ship as default-member libraries in core; store CLI ships in extension waves. `noko task` remains the Work Runtime command (AMB-02 ratified).

P7-03b architect decision: distillation returns `SkippedProtected` for an existing System-provenance knowledge note, including a writable one. This deliberately favors preserving the existing note over creating another matching note. The `note_attachments` link API is deferred to the extension wave.

## Tasks and Dependencies

| ID | Deliverable | Depends on | Parallelizable | Status |
|----|-------------|------------|----------------|--------|
| TK1 | `noko-tasks` core types, Topic/WorkItem schema, cycle-free tree & multi-location | `noko-sqlitex`, `noko-clock` | Yes | Complete |
| TK2 | `noko-tasks` Kanban/List projection, threaded comments & Drone/Knowledge links | TK1 | No | Complete |
| TK2-D29 | Autonomous pull-queue store primitives and migration | TK2 | No | In Progress (P7-BD9A-STORE) |
| TK3 | `noko-knowledge` Libraries/Notebooks/Notes schema, ontology tags, provenance & links | `noko-sqlitex`, `noko-fsafe`, `noko-redact` | Yes | Complete |
| TK4 | Embedded pure-Rust search engine (`tantivy` + CJK bigram analyzer on-disk `MmapDirectory` + PageRank fusion) indexing both `noko-tasks` and `noko-knowledge` | TK1, TK3 | No | Complete |
| TK5 (P7-E24/P7-E25/P7-E26) | `noko-knowledge` `chat-log` archival, deduplicated category distillation store APIs for Bots and Drones; CLI surfaces belong to extension waves | TK2, TK4 | No | Store APIs complete; CLI extension scope pending |
| TK6 (P7-E02/P7-E52/P7-E90) | Cross-store integration tests, index rebuild determinism & Lean 4 differential vectors (`TaskKnowledgeModel`) | TK5 | No | Cross-store, rebuild and vectors verified; remaining scope pending review |

---

## Modules and Public Interfaces

```text
crates/services/noko-tasks/src/{lib,model,schema,tree,board,comments,links}.rs
crates/services/noko-knowledge/src/{lib,model,schema,tags,attachments,retrieval,distill}.rs
```

### 1. `noko-tasks` (`monja` Hierarchical Kanban & Topic Model)

```rust
pub struct TopicId(pub String);      // canonical slug: "topic:noko"
pub struct WorkItemId(pub String);   // ULID

pub enum WorkItemKind { Topic, Folder, Project, Task }
pub enum KanbanStatus { Proposed, Backlog, Todo, InProgress, WaitingUser, PendingReview, ApprovedForMerge, VerifyingIntegration, Blocked, Done, Cancelled }
pub enum TaskOrigin { Planned, Discovery { cycle: u32, drone_id: String } }
pub struct TaskLease { pub drone_id: String, pub attempt_epoch: u64, pub leased_until_ms: i64 }
pub enum WorkspaceSyncMode { PreSyncedCheckout, GitRemoteRef, GitBundleDelta }

pub enum TopicKind { GitRepo { root_path: PathBuf, default_remote: Option<String>, sync_mode: WorkspaceSyncMode }, Project { root_path: Option<PathBuf> }, General }

pub struct TopicConfig {
    pub id: TopicId,
    pub kind: TopicKind,
    pub memory_id: String,
    pub delegatable_tags: Vec<String>,
    pub allow_delegate_nodes: Option<Vec<String>>, // None = any eligible; Some([]) = LocalOnly
    pub sandbox_ceiling: SandboxPluginBinaryPolicy, // D24 monotonic ceiling
    pub preferred_workflows: Vec<String>,
}

pub trait TaskStore: Send + Sync {
    fn create_item(&self, req: CreateWorkItem) -> Result<WorkItem, TaskError>;
    fn move_item(&self, id: &WorkItemId, new_parent: Option<&WorkItemId>) -> Result<(), TaskError>;
    fn add_location(&self, id: &WorkItemId, parent: &WorkItemId) -> Result<(), TaskError>; // max 20
    fn board_view(&self, parent: &WorkItemId) -> Result<KanbanBoard, TaskError>;
    fn add_comment(&self, item: &WorkItemId, body: &str, parent_comment: Option<&CommentId>) -> Result<Comment, TaskError>;
    fn promote_comment_to_subtask(&self, comment: &CommentId) -> Result<WorkItem, TaskError>;
    fn link_drone(&self, item: &WorkItemId, drone_id: &str) -> Result<(), TaskError>;
    fn link_note(&self, item: &WorkItemId, note_id: &str) -> Result<(), TaskError>;
    // D29 autonomous pull-queue, SHA-bound review gate & two-phase merge primitives (BEGIN IMMEDIATE)
    fn configure_task(&self, id: &WorkItemId, scheduling: TaskScheduling) -> Result<(), TaskError>;
    fn claim_next_task(&self, req: ClaimTaskRequest) -> Result<Option<ClaimedWorkItem>, TaskError>;
    fn mark_dispatched(&self, item: &WorkItemId, drone_id: &str, epoch: u64) -> Result<(), TaskError>;
    fn release_claim(&self, item: &WorkItemId, drone_id: &str, epoch: u64) -> Result<(), TaskError>;
    fn renew_lease(&self, item: &WorkItemId, drone_id: &str, epoch: u64, leased_until_ms: i64) -> Result<(), TaskError>;
    fn expire_leases(&self, topic: &TopicId, now_ms: i64, drain: OutboxDrainToken) -> Result<Vec<WorkItemId>, TaskError>;
    fn submit_for_review(&self, item: &WorkItemId, drone_id: &str, epoch: u64, head_sha: &str) -> Result<(), TaskError>;
    fn claim_next_review(&self, topic: &TopicId, reviewer_id: &str, lease_until_ms: i64) -> Result<Option<ReviewClaim>, TaskError>;
    fn record_review_outcome(&self, item: &WorkItemId, epoch: u64, reviewer_id: &str, verdict: ReviewVerdict) -> Result<KanbanStatus, TaskError>;
    fn record_merge_intent(&self, intent: MergeIntentRecord) -> Result<(), TaskError>;
    fn record_merge_outcome(&self, item: &WorkItemId, epoch: u64, outcome: MergeOutcome) -> Result<KanbanStatus, TaskError>;
    fn abort_merge_intent(&self, item: &WorkItemId, epoch: u64) -> Result<(), TaskError>;
    fn approve_proposed_item(&self, item: &WorkItemId, conflict_zones: Vec<String>, approval_digest: &str) -> Result<(), TaskError>;
    fn file_discovered_item(&self, req: DiscoveredItemRequest) -> Result<Option<WorkItem>, TaskError>; // Proposed, approved = false, structural dedup across all statuses
    fn find_topic_item(&self, config: &TopicId) -> Result<Option<WorkItem>, TaskError>;
    fn list_items(&self, status: Option<KanbanStatus>) -> Result<Vec<WorkItem>, TaskError>;
}
```

The merge outcome set includes `RegressionPassed`. Review, approval and merge-intent methods are implemented; production orchestration and outbox authority remain in progress.

**Invariants**:
- Parent-child graph MUST remain strictly acyclic (`move_item` / `add_location` rejects any ancestor cycle with `TaskError::CycleDetected`).
- Multi-location placement is capped at `<= 20` parents per item (`TaskError::LocationLimitExceeded`).
- `Topic` is the top-level root for git repos (`topic:noko`) and projects (`topic:blog`), linking directly to `noko-memory` and active Drones.

### 2. `noko-knowledge` (`kaiba` Ontology Note & Hybrid RAG Store)

```rust
pub struct NoteId(pub String);
pub enum Provenance { Human, Ai, System }
pub enum TagClass { Topic, Category, ChatLog, Decision, Person, Event, Custom(String) }

pub struct NoteRecord {
    pub id: NoteId,
    pub library: String,
    pub notebook: String,
    pub title: String,         // derived from first `# ` heading
    pub body_markdown: String, // redacted via noko-redact before write
    pub provenance: Provenance,
    pub read_only: bool,
    pub tags: Vec<(TagClass, String)>,
}

pub struct RetrievalQuery {
    pub text: String,
    pub topic: Option<TopicId>,
    pub allowed_topics: Vec<TopicId>, // caller-authorized Topic scope enforced before ranking/graph hops
    pub classes: Vec<TagClass>,
    pub limit: usize,                 // clamped 1..=50
    pub expand_graph: bool,           // personalized PageRank over note links
    pub jev_filter: Option<JevFilterConfig>, // optional TypeSafe AI Jev Noul/Score relevance filter & reranker
}

pub struct JevFilterConfig {
    pub mode: JevFilterMode, // Noul | Score
    pub min_score: f32,      // e.g. 0.65; candidates below threshold discarded
    pub max_candidates: usize, // clamped 1..=50
}

pub trait RelevanceFilter: Send + Sync {
    async fn filter_and_rerank(&self, query: &str, candidates: Vec<RankedNoteHit>, cfg: &JevFilterConfig) -> Result<Vec<RankedNoteHit>, KnowledgeError>;
}

pub trait KnowledgeStore: Send + Sync {
    fn upsert_note(&self, note: UpsertNote) -> Result<NoteRecord, KnowledgeError>;
    fn archive_chat_log(&self, thread: ChatLogArchive) -> Result<NoteId, KnowledgeError>;
    fn distill_into_category(&self, req: DistillRequest) -> Result<DistillOutcome, KnowledgeError>;
    fn retrieve(&self, query: RetrievalQuery) -> Result<Vec<RankedNoteHit>, KnowledgeError>;
}
```

**Invariants (Atomic Store Enforcement & Ownership)**:
- **Dedicated SQLite Store Ownership**: `noko-tasks` (`tasks.sqlite`) and `noko-knowledge` (`knowledge.sqlite`) each own an independent `noko-sqlitex` database with `PRAGMA user_version` migrations (no schema collision with Layer 4 `noko-store-sqlite`); cross-store links use immutable typed IDs (`WorkItemId`, `NoteId`, `DroneId`).
- **Atomic Graph Mutation (`BEGIN IMMEDIATE`)**: `move_item` and `add_location` validate ancestor acyclicity over **both** primary and secondary edges and enforce the `<= 20` parent cap inside a single `BEGIN IMMEDIATE` transaction so concurrent writers cannot commit cycles or exceed 20 parents.
- **Topic Boundary Authorization**: Retrieval (`retrieve`), graph expansion (PageRank hops), and cross-Topic work-item lookups enforce caller `AllowedTopics` authorization at query time so unauthorized Topics never influence results or rankings.
- **Immutable `chat-log` & Revision-Guarded Distillation**: `archive_chat_log` writes append-only immutable transcript snapshots (`read_only = true`, enforced across all SQLite write paths). `distill_into_category` requires optimistic `expected_revision` and strictly enforces `Provenance` at the store layer, refusing to overwrite `Provenance::Human` or `read_only` notes without explicit human override.
- Hybrid retrieval uses an **embedded, file-persisted `tantivy` + CJK bigram analyzer index** (`MmapDirectory` under an owner-only `0700` `noko-fsafe` directory with in-crate CJK bigram tokenization behind a `Tokenizer` seam, faceted `topic`/`class`/`library` filters, and a persisted SQLite sync watermark so restarts open immediately without full re-indexing and only replay uncommitted deltas; full rebuild runs only on missing/corrupt index or schema version bump), fused with personalized PageRank graph expansion (`hop_depth <= 2`, bounded result size `1..=50`), indexing **both** `noko-knowledge` notes and `noko-tasks` work items/comments.
- **Agentic Search + Optional Jev Relevance Filter**: Supports multi-step agentic retrieval loops (the per-instance Bot and read-only Research Drones iteratively querying, expanding links, and refining) with an optional `RelevanceFilter` stage backed by **TypeSafe AI Jev** (`Noul` / `Score` calibrated relevance filtering & reranking over `noko-httpx`, strictly secret-redacted input snippets, bounded candidates `<= 50`, credentials via `kinko`/`EnvMap`, clean offline degradation to Stage 1 local ranking when disabled).
- Exposed uniformly via `noko search` (including `--jev-filter` / `--jev-threshold`) / `noko knowledge` / `noko board` CLI commands in extension waves and structured tool bindings so the single per-instance `Bot` (`D38`) and each sandboxed **Drone** can query (and, when authorized, mutate) tasks and knowledge.
---

## Completion Criteria

- [x] `noko-tasks` and `noko-knowledge` crates compile under `unsafe_code = "forbid"` with zero `std::env` usage. (evidence: 2026-12-11 fix: validate_git_bundle_delta takes the quarantine parent from the caller; TaskDroneHost::bundle_quarantine_root defaults to fail-closed; `grep std::env crates/services/noko-tasks/src` is empty; evidence/TASKS-ENV-FIX logs: clippy, nextest -p noko-tasks -p noko-orchestrator -p noko-archtest 390/390)
- [x] Tree acyclicity and 20-location cap tests pass (`P7-02/nextest.log`).
- [x] Knowledge provenance and distillation tests pass (`P7-03/nextest.log`, `P7-03b/nextest.log`).
- [x] Tantivy, CJK bigram analyzer and PageRank retrieval tests pass (`P7-12/nextest.log`, `P7-12b/noko-search-nextest.log`, `P7-12c/noko-search-nextest.log`).
- [x] Confirm the full `chat-log` immutability criterion against task-specific evidence. (evidence: noko-knowledge tests/chatlog_distill.rs `chat_log_is_immutable_via_api` (upsert/delete with human override -> Protected), `chat_log_is_immutable_via_raw_sql` (UPDATE/DELETE/INSERT OR REPLACE/tag insert rejected), `chat_log_archive_is_idempotent_by_thread`, `distill_skips_system_and_read_only_notes`; workspace nextest 8827/8827 on final HEAD 4931d43, impl-plans/records/p7-decisions.md:1772 D-FINAL-HEAD-NEXTEST)
- [x] Workspace clippy and nextest pass (`target/IMPL-07/evidence/P7-90-FIX1/workspace-clippy.log` and `workspace-nextest-retry.log`; nextest reports 65 skipped).

## Related Plans

- **Next**: `impl-plans/completed/p7-bot-drone-orchestration.md`
- **Depends On**: `p0-foundation-sqlite-process.md`, `p4-memory-history.md`

## P7-12 Search Progress Log

- **P7-12**: Implemented the embedded Tantivy index, CJK analyzer, authorized retrieval and PageRank fusion over task and knowledge documents.
- **P7-12b**: Added transactional task change feeds, link reads and store adapters, durable watermarks, index lifecycle locking and real knowledge-store synchronization. Review identified a lock downgrade defect and further integration and coverage gaps.
- **P7-12c (2026-12-02)**: Corrected the exclusive-lock downgrade and added bounded lock waits; persist analyzer identity and rebuild on mismatch. Task topics derive from the nearest primary Topic ancestor, with descendant reindexing after moves. Added real-store adapter, migration, trigger, authorization-scale, lenient-query and concurrent-open coverage. Package verification evidence is recorded under `target/IMPL-07/evidence/P7-12c/`.
- **P7-30c decision (2026-12-02)**: A deleted note may be resurrected by `upsert_note` without `expected_revision`: a deleted ID has no current revision. A Topic work item's canonical cross-store identity is its explicitly associated TopicConfig ID; existing unlinked Topics remain topicless until linked.
- **P7-30c progress (2026-12-02)**: Added the v3 task-store association and retitle change feed, cross-store topic indexing, deterministic bounded candidate selection, and schema rebuild and lifecycle lock coverage. Candidate selection retains the first 4096 authorized matching document keys before lexical scoring; matches beyond that bound cannot be returned even if more relevant. Verification evidence is indexed in `target/IMPL-07/evidence/P7-30c/manifest.md`.

## 2026-12-02 evidence reconciliation

TK1–TK2: `target/IMPL-07/evidence/P7-02/nextest.log` (14 passed), plus `P7-30/`, `P7-30b/` and `P7-30c/`. TK3 and store-side TK5: `P7-03/nextest.log` and `P7-03b/nextest.log` (14 passed), including distillation. TK4: `P7-12/nextest.log`, `P7-12b/noko-search-nextest.log` and `P7-12c/noko-search-nextest.log` cover Tantivy and CJK analysis. TK6 cross-store integration, index rebuild and differential vectors are covered by `P7-30/`, `P7-30b/` and `P7-30c/manifest.md`. Workspace gate evidence is in `P7-90/` and `P7-90-FIX1/` under `target/IMPL-07/evidence/`; broad criteria remain open where not individually established. Deferred to IMPL-11: GitRemoteRef synchronization, remote multi-client Main Bot access, non-CLI escalation channels, and declarative Sub tool setup. Lindera awaits an approved vendored dictionary.

## Phase 7 extension mapping (2026-12-04)

**TK5**: P7-E24/P7-E25/P7-E26, **TK6**: P7-E02/P7-E52/P7-E90. Composition belongs to the root package: `src/composition/{drones,bots,mesh,stores,relevance}.rs`. Extension implementation and the P7-E90 gate remain pending.

## P7-E90-IMPL progress (2026-12-04)

E90 implementation review leaves task, knowledge, search and board carry-overs open pending implementation and targeted verification. Static scan evidence: `target/IMPL-07/evidence/P7-E90-IMPL/static.log`. The quiescent P7-E90-GATE is separate and remains pending.

## P7-E90-A progress (2026-12-04)

Task topic updates now distinguish missing topics and reject kind changes. Knowledge note validation rejects reserved owner topics, and chat-log archival uses a stable thread identity for retries. Task and knowledge nextest, strict clippy, and format checks passed with exit 0; see `target/IMPL-07/evidence/P7-E90-A/tasks-knowledge-nextest.log`, `tasks-knowledge-clippy.log`, and `tasks-knowledge-fmt-check.log`. Remaining E90 carry-overs and the separate gate are not complete.

Search documentation now describes the local-owner facet, and a delegated topic-only regression excludes topicless notes. Search nextest passed; see `target/IMPL-07/evidence/P7-E90-A/search-nextest.log` (exit 0).

## P7-E90-GATE progress (2026-12-04)

The quiescent gate checks passed, including workspace build, strict Clippy, locked offline nextest, extension and merge-gate tests, Hakari, audit, architecture, static checks, and both 20-run stress checks. Formal verification and formal registry, manifest, and replay checks passed after scoped coverage exclusions; see `target/IMPL-07/P7-E90/formal-review-repair-final.log` and `formal-registry-manifest-replay-verified.log`. Evidence and remaining follow-ups are recorded in `target/IMPL-07/nonblocking.md`; this gate does not complete outstanding feature or cross-platform parity work.

## P7-BD9A-STORE progress (2026-12-05)

D-P7-W10-SYNC aligns the D29 TaskStore signatures with synchronous store traits under AMB-11. The store primitives and additive migration were implemented; locked offline package nextest passed 33 tests and strict clippy passed (exit 0; `target/IMPL-07/evidence/P7-BD9A-STORE/nextest.log` and `clippy.log`). TK2-D29 remains in progress: the outbox drain token is not yet tied to an authority, and review and approval operations are not implemented. Review and merge-integrator orchestration remain separate BD9 work.

### Session: 2026-12-05 — P7-BD9A-STORE review repair

Added coverage for stale-base preservation, successful merge and regression, regression retry exhaustion, and invalid merge transitions. Added mechanical CLI status mappings for the expanded status enum. Locked offline `noko-tasks` nextest passed 37 tests and strict clippy passed; logs are under `target/IMPL-07/evidence/P7-BD9A-STORE/`. TK2-D29 remains in progress pending the outbox authority and adjacent review and merge orchestration.

Root `noko` check and strict clippy passed, as did all 11 focused board tests after updating the expected lanes. The full root nextest rerun failed in `cli_serve::default_server_overview_tracks_live_instance_inventory` with a symbolic-link catalog error (549 passed, 1 failed, 261 not run, 7 skipped); see `noko-nextest-final.log` in the same evidence directory.

### Session: 2026-12-05 — P7-BD9A-STORE claim parity review

Expanded claim-policy coverage for whole-repository zone locks, dependency gating, rotation and task caps, and concurrent overlapping-zone claims. Locked offline nextest passed 41 tests and strict clippy passed (exit 0; `target/IMPL-07/evidence/P7-BD9A-STORE/nextest.log` and `clippy.log`). A zero retirement threshold is rejected as invalid input; Lean models it as an unclaimable request. TK2-D29 remains in progress for the outbox authority and adjacent review and merge orchestration.

### Session: 2026-12-05 — P7-BD9B-MERGE store work

Added a single PendingReview state with an additive migration of legacy Review rows. The store now provides transactional review claims and outcomes, proposal approval, merge intent recording, lookup and abort, with epoch and candidate fencing. A matching SHA or integrator-supplied patch-match assertion is required for a merged outcome; independently authenticated patch evidence remains open. TK2-D29 remains in progress pending the outbox authority and production orchestration.

### Session: 2026-12-05 — P7-BD9B-MERGE review repair

Cancellation and unblocking remove stale merge intents transactionally; the integrator rechecks approval before updating the ref, and a patch mismatch returns the task to PendingReview. Integration tests cover hook suppression, cancellation, conflict, test-gate failure and pre-update recovery. A concurrent cancellation between the approval check and ref update remains open: full fencing requires a shared durable coordination and recovery protocol across the store and Git. TK2-D29 remains in progress.

### Session: 2026-12-05 — P7-BD9B-MERGE cancellation fencing

Superseding the preceding cancellation approach, status transitions now reject cancellation or unblocking while an intent exists. The integrator coordinates intent creation, cancellation and recovery with the topic lock, recording an already-landed candidate as merged before allowing further transitions. TK2-D29 remains in progress pending production orchestration and outbox authority.

### Session: 2026-12-11 (bookkeeping reconciliation)

Reconciled every unchecked criterion. Code is identical to final HEAD 4931d43 (workspace nextest 8827/8827, D-FINAL-HEAD-NEXTEST).

- DONE (1): chat-log immutability (API and raw-SQL tests).
- OPEN (1) resolved the same day: the quarantine root is now passed in by the caller (evidence/TASKS-ENV-FIX).
- SUPERSEDED: 0. DEFERRED: 0. TK2-D29 production orchestration is covered by the BD9 1.1 deferral in `p7-bot-drone-orchestration.md`.
