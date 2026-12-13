//! SQLite runtime persistence for workflow sessions.
#![forbid(unsafe_code)]

pub mod attempt_proof;
pub mod auxiliary;
pub mod backend_events;
pub mod compact;
pub mod definition_apply;
pub mod definition_history;
mod error;
mod execution_route;
pub mod fanout;
pub mod inbound_receipts;
pub mod journal;
mod local_fanout;
mod local_fanout_admission;
mod local_fanout_cancel;
mod local_fanout_deps;
mod local_fanout_publication;
mod local_fanout_read;
mod local_fanout_recovery;
pub mod loop_baseline;
pub mod manager_control;
pub mod monitor_authority;
pub mod payload;
pub mod policy;
mod root_recovery;
pub mod routine;
pub mod schema;
pub mod session;
pub mod tx;
pub mod workflow_context_history;
pub mod workflows;

pub use local_fanout_cancel::end_descendants_after_owner_loss;
pub use noko_sqlitex::turso::Connection;
pub use session::admission::is_work_owned;
pub use session::{OwnedSnapshotWithAdmission, SqliteStore};
pub use tx::Tx;

#[cfg(test)]
mod session_diff_tests;
#[cfg(test)]
mod session_tests;
#[cfg(test)]
pub(crate) mod test_db;

pub mod git_lineage;

pub mod git_predecessor_read;
