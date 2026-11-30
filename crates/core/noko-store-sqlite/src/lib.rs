//! SQLite runtime persistence for workflow sessions.
#![forbid(unsafe_code)]

pub mod auxiliary;
pub mod definition_history;
pub mod journal;
pub mod payload;
pub mod policy;
pub mod routine;
pub mod schema;
pub mod session;
pub mod tx;

pub use session::{OwnedSnapshotWithAdmission, SqliteStore};
pub use tx::Tx;

#[cfg(test)]
mod session_tests;
