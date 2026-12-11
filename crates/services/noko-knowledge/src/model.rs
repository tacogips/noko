use serde::{Deserialize, Serialize};
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NoteId(pub Uuid);
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Provenance {
    Human,
    Ai,
    System,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum TagClass {
    Topic,
    Category,
    ChatLog,
    Decision,
    Person,
    Event,
    Custom(String),
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum NoteCategory {
    ChatLog,
    Knowledge,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NoteRecord {
    pub id: NoteId,
    pub library: String,
    pub notebook: String,
    pub title: String,
    pub body_markdown: String,
    pub provenance: Provenance,
    pub read_only: bool,
    pub category: NoteCategory,
    pub revision: u64,
    pub topic: Option<String>,
    pub tags: Vec<(TagClass, String)>,
}
#[derive(Debug, Clone)]
pub struct UpsertNote {
    pub id: Option<NoteId>,
    pub library: String,
    pub notebook: String,
    pub body_markdown: String,
    pub provenance: Provenance,
    pub tags: Vec<(TagClass, String)>,
    pub topic: Option<String>,
    pub expected_revision: Option<u64>,
    pub actor: Provenance,
    pub human_override: bool,
}
#[derive(Debug, Clone)]
pub struct ChatLogArchive {
    pub library: String,
    pub notebook: String,
    pub thread_ref: String,
    pub topic: Option<String>,
    pub transcript: Vec<String>,
    pub linked_artifact_refs: Vec<String>,
}
#[derive(Debug, Clone)]
pub struct DistillRequest {
    pub source_chat_log: NoteId,
    pub library: String,
    pub notebook: String,
    pub title: String,
    pub body_markdown: String,
    pub topic: Option<String>,
    pub tags: Vec<(TagClass, String)>,
    pub expected_revision: Option<u64>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DistillOutcome {
    Created(NoteId),
    Updated(NoteId, u64),
    SkippedProtected(NoteId),
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Change {
    pub seq: u64,
    pub entity_kind: String,
    pub entity_id: String,
    pub op: String,
    pub at: String,
}

/// A directed link between two notes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NoteLink {
    pub src: NoteId,
    pub dst: NoteId,
    pub kind: String,
}
