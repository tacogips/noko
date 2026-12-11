//! MainBot-owned research engine: persistent research threads, read-only Research Drones and promotion (D38).

mod drone;
mod promote;
mod rag;
mod thread;
pub use drone::ResearchDrones;
pub use promote::{PromoteError, promote};
pub use rag::{AskError, ResearchEngine, ResearchTurn};
pub use thread::{
    ResearchThread, ResearchThreadStore, ResearchTurnRecord, ThreadClosedHook, ThreadError,
    ThreadStatus, TurnRole,
};

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE IF NOT EXISTS research_thread_failures (thread_ref TEXT PRIMARY KEY REFERENCES research_threads(thread_ref)); CREATE TABLE IF NOT EXISTS research_threads (thread_ref TEXT PRIMARY KEY, topic TEXT NOT NULL, status TEXT NOT NULL CHECK(status IN ('Open','Closed')), created_at TEXT NOT NULL, closed_at TEXT, chat_log_note TEXT); CREATE TABLE IF NOT EXISTS research_turns (thread_ref TEXT NOT NULL REFERENCES research_threads(thread_ref), seq INTEGER NOT NULL, role TEXT NOT NULL CHECK(role IN ('User','Bot','DroneRef')), text TEXT NOT NULL, cited_doc_keys_json TEXT NOT NULL, drone_id TEXT, PRIMARY KEY(thread_ref,seq));";
