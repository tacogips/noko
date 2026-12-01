# Phase 7 Native Tasks (`monja`) and Knowledge (`kaiba`) Stores Implementation Plan

**Status**: Planning (Gated by D17/D21 Lean 4 `Services/TaskKnowledgeModel.lean` proof & design closure)
**Design Reference**: [design-bot-drone-orchestration.md](../../design-docs/specs/design-bot-drone-orchestration.md) (§§1.1, 1.3, 4.4, 6.1, 10), [decisions.md](../../design-docs/specs/decisions.md) (`D17`, `D19`, `D21`, `D25`)
**Created**: 2026-12-01
**Last Updated**: 2026-12-01

---

## Design Document Reference

**Source**: `design-docs/specs/design-bot-drone-orchestration.md` (§4.4, §6.1)

### Summary
Implement two local-first SQLite domain crates natively in `noko` without legacy `riela` compatibility shims (`D25`):
1. **`noko-tasks`** (`crates/services/noko-tasks`): Unified hierarchical work-item tree and Kanban board store modeled on `tacogips/monja` (Topics/Folders/Projects -> Tasks -> Subtasks, multi-location placement capped at 20, List & Board views, threaded comments convertible to subtasks, Drone & Knowledge links).
2. **`noko-knowledge`** (`crates/services/noko-knowledge`): Ontology-oriented Markdown knowledge store modeled on `tacogips/kaiba` (Libraries -> Notebooks -> Notes, ontology tags/classes, explicit provenance `human | ai | system`, note links, content-addressed attachments, `chat-log` archival vs. distilled knowledge categories, and hybrid SQLite FTS5 + tag/class + personalized PageRank retrieval).

### Scope
**Included**: Domain types, SQLite schemas/migrations over `noko-sqlitex`, acyclicity & provenance invariants, hybrid FTS5/PageRank retrieval, `chat-log` archival and non-destructive category distillation APIs, and `noko-redact` integration.
**Excluded**: External `kaiba`/`monja` HTTP servers, legacy `riela` `/note` SPA, WorkOS/Cloudflare auth, and GPUI rendering.

---

## Tasks and Dependencies

| ID | Deliverable | Depends on | Parallelizable | Status |
|----|-------------|------------|----------------|--------|
| TK1 | `noko-tasks` core types, Topic/WorkItem schema, cycle-free tree & multi-location | `noko-sqlitex`, `noko-clock` | Yes | NOT_STARTED |
| TK2 | `noko-tasks` Kanban/List projection, threaded comments & Drone/Knowledge links | TK1 | No | NOT_STARTED |
| TK3 | `noko-knowledge` Libraries/Notebooks/Notes schema, ontology tags, provenance & links | `noko-sqlitex`, `noko-fsafe`, `noko-redact` | Yes | NOT_STARTED |
| TK4 | Embedded pure-Rust search engine (`tantivy` w/ CJK tokenization + SQLite FTS5 + PageRank fusion) indexing both `noko-tasks` and `noko-knowledge` | TK1, TK3 | No | NOT_STARTED |
| TK5 | `noko-knowledge` `chat-log` archival, deduplicated category distillation & CLI/tool surface (`noko search`, `noko knowledge`, `noko task`) for Bots and Drones | TK2, TK4 | No | NOT_STARTED |
| TK6 | Cross-store integration tests, index rebuild determinism & Lean 4 differential vectors (`TaskKnowledgeModel`) | TK5 | No | NOT_STARTED |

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
    async fn create_item(&self, req: CreateWorkItem) -> Result<WorkItem, TaskError>;
    async fn move_item(&self, id: &WorkItemId, new_parent: Option<&WorkItemId>) -> Result<(), TaskError>;
    async fn add_location(&self, id: &WorkItemId, parent: &WorkItemId) -> Result<(), TaskError>; // max 20
    async fn board_view(&self, parent: &WorkItemId) -> Result<KanbanBoard, TaskError>;
    async fn add_comment(&self, item: &WorkItemId, body: &str, parent_comment: Option<&CommentId>) -> Result<Comment, TaskError>;
    async fn promote_comment_to_subtask(&self, comment: &CommentId) -> Result<WorkItem, TaskError>;
    async fn link_drone(&self, item: &WorkItemId, drone_id: &str) -> Result<(), TaskError>;
    async fn link_note(&self, item: &WorkItemId, note_id: &str) -> Result<(), TaskError>;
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
    async fn upsert_note(&self, note: UpsertNote) -> Result<NoteRecord, KnowledgeError>;
    async fn archive_chat_log(&self, thread: ChatLogArchive) -> Result<NoteId, KnowledgeError>;
    async fn distill_into_category(&self, req: DistillRequest) -> Result<DistillOutcome, KnowledgeError>;
    async fn retrieve(&self, query: RetrievalQuery) -> Result<Vec<RankedNoteHit>, KnowledgeError>;
}
```

**Invariants (Atomic Store Enforcement & Ownership)**:
- **Dedicated SQLite Store Ownership**: `noko-tasks` (`tasks.sqlite`) and `noko-knowledge` (`knowledge.sqlite`) each own an independent `noko-sqlitex` database with `PRAGMA user_version` migrations (no schema collision with Layer 4 `noko-store-sqlite`); cross-store links use immutable typed IDs (`WorkItemId`, `NoteId`, `DroneId`).
- **Atomic Graph Mutation (`BEGIN IMMEDIATE`)**: `move_item` and `add_location` validate ancestor acyclicity over **both** primary and secondary edges and enforce the `<= 20` parent cap inside a single `BEGIN IMMEDIATE` transaction so concurrent writers cannot commit cycles or exceed 20 parents.
- **Topic Boundary Authorization**: Retrieval (`retrieve`), graph expansion (PageRank hops), and cross-Topic work-item lookups enforce caller `AllowedTopics` authorization at query time so unauthorized Topics never influence results or rankings.
- **Immutable `chat-log` & Revision-Guarded Distillation**: `archive_chat_log` writes append-only immutable transcript snapshots (`read_only = true`, enforced across all SQLite write paths). `distill_into_category` requires optimistic `expected_revision` and strictly enforces `Provenance` at the store layer, refusing to overwrite `Provenance::Human` or `read_only` notes without explicit human override.
- Hybrid retrieval sits behind a pluggable `SearchBackend` trait whose default is an **embedded, file-persisted `tantivy` + `lindera` index** (`MmapDirectory` under an owner-only `0700` `noko-fsafe` directory with `lindera` Japanese tokenization, faceted `topic`/`class`/`library` filters, and a persisted SQLite sync watermark so restarts open immediately without full re-indexing and only replay uncommitted deltas; full rebuild runs only on missing/corrupt index or schema version bump), with optional external **Quickwit** / **Meilisearch** HTTP backends and SQLite FTS5 fallback, fused with personalized PageRank graph expansion (`hop_depth <= 2`, bounded result size `1..=50`), indexing **both** `noko-knowledge` notes and `noko-tasks` work items/comments.
- **Agentic Search + Optional Jev Relevance Filter**: Supports multi-step agentic retrieval loops (KnowledgeBot / Research Drones iteratively querying, expanding links, and refining) with an optional `RelevanceFilter` stage backed by **TypeSafe AI Jev** (`Noul` / `Score` calibrated relevance filtering & reranking over `noko-httpx`, strictly secret-redacted input snippets, bounded candidates `<= 50`, credentials via `kinko`/`EnvMap`, clean offline degradation to Stage 1 local ranking when disabled).
- Exposed uniformly via `noko search` (including `--jev-filter` / `--jev-threshold`) / `noko knowledge` / `noko task` CLI commands and structured tool bindings so `MainBot`, `KnowledgeBot`, and each sandboxed **Drone** can query (and, when authorized, mutate) tasks and knowledge.

---

## Completion Criteria

- [ ] `noko-tasks` and `noko-knowledge` crates compile under `unsafe_code = "forbid"` with zero `std::env` usage.
- [ ] Tree acyclicity, 20-location cap, `chat-log` immutability, provenance preservation, and FTS5 + PageRank retrieval unit/integration tests pass.
- [ ] `CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings` and `cargo nextest run` pass.

## Related Plans

- **Next**: `impl-plans/active/p7-bot-drone-orchestration.md`
- **Depends On**: `p0-foundation-sqlite-process.md`, `p4-memory-history.md`
