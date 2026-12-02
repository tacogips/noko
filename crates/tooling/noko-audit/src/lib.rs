//! Independent cutover completeness predicates and source inventory adapters.
use noko_workspace_hack as _;

mod cli;
mod connections;
mod inventory;
pub mod io;
mod model;
mod routes;
pub mod wire;
pub use io::{
    AuditError, AuditReport, GateEvidence, Ledgers, PinnedTrees, audit,
    extract_required_defect_ids, extract_required_ids,
};
pub use model::*;
