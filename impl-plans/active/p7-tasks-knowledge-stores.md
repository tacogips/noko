# Phase 7 Native Tasks (`monja`) and Knowledge (`kaiba`) Stores Implementation Plan

**Status**: In Progress (core store and search delivered; extension scope remains)
**Design Reference**: [design-bot-drone-orchestration.md](../../design-docs/specs/design-bot-drone-orchestration.md) (§§1.1, 1.3, 4.4, 6.1, 10), [decisions.md](../../design-docs/specs/decisions.md) (`D17`, `D19`, `D21`, `D25`)
**Created**: 2026-12-01
**Last Updated**: 2026-12-02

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

Ratified decisions: AMB-11 uses synchronous store and registry traits, reserving async for subprocess and HTTP calls. AMB-12 uses UUID v7 IDs. AMB-13 uses tantivy and an in-crate CJK bigram analyzer behind a Tokenizer seam; lindera is deferred pending an approved vendored dictionary. AMB-14 makes SQLite the source of truth and tantivy the sole text index, with no FTS5. AMB-15 deduplicates by (library, notebook, topic, normalized title slug): only Ai-provenance, non-read-only notes may be updated, and only when expected_revision matches. TK1–TK4, store-side TK5 and TK6 ship as default-member libraries in core; store CLI ships in extension waves. `noko task` remains the Work Runtime command (AMB-02 ratified).

P7-03b architect decision: distillation returns `SkippedProtected` for an existing System-provenance knowledge note, including a writable one. This deliberately favors preserving the existing note over creating another matching note. The `note_attachments` link API is deferred to the extension wave.

## Tasks and Dependencies

| ID | Deliverable | Depends on | Parallelizable | Status |
|----|-------------|------------|----------------|--------|
| TK1 | `noko-tasks` core types, Topic/WorkItem schema, cycle-free tree & multi-location | `noko-sqlitex`, `noko-clock` | Yes | Complete |
| TK2 | `noko-tasks` Kanban/List projection, threaded comments & Drone/Knowledge links | TK1 | No | Complete |
| TK3 | `noko-knowledge` Libraries/Notebooks/Notes schema, ontology tags, provenance & links | `noko-sqlitex`, `noko-fsafe`, `noko-redact` | Yes | Complete |
| TK4 | Embedded pure-Rust search engine (`tantivy` + CJK bigram analyzer on-disk `MmapDirectory` + PageRank fusion) indexing both `noko-tasks` and `noko-knowledge` | TK1, TK3 | No | Complete |
| TK5 | `noko-knowledge` `chat-log` archival, deduplicated category distillation store APIs for Bots and Drones; CLI surfaces belong to extension waves | TK2, TK4 | No | Store APIs complete; CLI extension scope pending |
| TK6 | Cross-store integration tests, index rebuild determinism & Lean 4 differential vectors (`TaskKnowledgeModel`) | TK5 | No | Cross-store, rebuild and vectors verified; remaining scope pending review |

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
pub enum KanbanStatus { Backlog, Todo, InProgress, WaitingUser, Review, Done, Cancelled }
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
}
```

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
- **Agentic Search + Optional Jev Relevance Filter**: Supports multi-step agentic retrieval loops (KnowledgeBot / Research Drones iteratively querying, expanding links, and refining) with an optional `RelevanceFilter` stage backed by **TypeSafe AI Jev** (`Noul` / `Score` calibrated relevance filtering & reranking over `noko-httpx`, strictly secret-redacted input snippets, bounded candidates `<= 50`, credentials via `kinko`/`EnvMap`, clean offline degradation to Stage 1 local ranking when disabled).
- Exposed uniformly via `noko search` (including `--jev-filter` / `--jev-threshold`) / `noko knowledge` / `noko board` CLI commands in extension waves and structured tool bindings so `MainBot`, `KnowledgeBot`, and each sandboxed **Drone** can query (and, when authorized, mutate) tasks and knowledge.

---

## Completion Criteria

- [ ] `noko-tasks` and `noko-knowledge` crates compile under `unsafe_code = "forbid"` with zero `std::env` usage.
- [x] Tree acyclicity and 20-location cap tests pass (`P7-02/nextest.log`).
- [x] Knowledge provenance and distillation tests pass (`P7-03/nextest.log`, `P7-03b/nextest.log`).
- [x] Tantivy, CJK bigram analyzer and PageRank retrieval tests pass (`P7-12/nextest.log`, `P7-12b/noko-search-nextest.log`, `P7-12c/noko-search-nextest.log`).
- [ ] Confirm the full `chat-log` immutability criterion against task-specific evidence.
- [x] Workspace clippy and nextest pass (`target/IMPL-07/evidence/P7-90-FIX1/workspace-clippy.log` and `workspace-nextest-retry.log`; nextest reports 65 skipped).

## Related Plans

- **Next**: `impl-plans/active/p7-bot-drone-orchestration.md`
- **Depends On**: `p0-foundation-sqlite-process.md`, `p4-memory-history.md`

## P7-12 Search Progress Log

- **P7-12**: Implemented the embedded Tantivy index, CJK analyzer, authorized retrieval and PageRank fusion over task and knowledge documents.
- **P7-12b**: Added transactional task change feeds, link reads and store adapters, durable watermarks, index lifecycle locking and real knowledge-store synchronization. Review identified a lock downgrade defect and further integration and coverage gaps.
- **P7-12c (2026-12-02)**: Corrected the exclusive-lock downgrade and added bounded lock waits; persist analyzer identity and rebuild on mismatch. Task topics derive from the nearest primary Topic ancestor, with descendant reindexing after moves. Added real-store adapter, migration, trigger, authorization-scale, lenient-query and concurrent-open coverage. Package verification evidence is recorded under `target/IMPL-07/evidence/P7-12c/`.
- **P7-30c decision (2026-12-02)**: A deleted note may be resurrected by `upsert_note` without `expected_revision`: a deleted ID has no current revision. A Topic work item's canonical cross-store identity is its explicitly associated TopicConfig ID; existing unlinked Topics remain topicless until linked.
- **P7-30c progress (2026-12-02)**: Added the v3 task-store association and retitle change feed, cross-store topic indexing, deterministic bounded candidate selection, and schema rebuild and lifecycle lock coverage. Candidate selection retains the first 4096 authorized matching document keys before lexical scoring; matches beyond that bound cannot be returned even if more relevant. Verification evidence is indexed in `target/IMPL-07/evidence/P7-30c/manifest.md`.

## 2026-12-02 evidence reconciliation

TK1–TK2: `target/IMPL-07/evidence/P7-02/nextest.log` (14 passed), plus `P7-30/`, `P7-30b/` and `P7-30c/`. TK3 and store-side TK5: `P7-03/nextest.log` and `P7-03b/nextest.log` (14 passed), including distillation. TK4: `P7-12/nextest.log`, `P7-12b/noko-search-nextest.log` and `P7-12c/noko-search-nextest.log` cover Tantivy and CJK analysis. TK6 cross-store integration, index rebuild and differential vectors are covered by `P7-30/`, `P7-30b/` and `P7-30c/manifest.md`. Workspace gate evidence is in `P7-90/` and `P7-90-FIX1/` under `target/IMPL-07/evidence/`; broad criteria remain open where not individually established. Deferred to IMPL-11: GitRemoteRef synchronization, remote multi-client Main Bot access, non-CLI escalation channels, and declarative Sub tool setup. Lindera awaits an approved vendored dictionary.
