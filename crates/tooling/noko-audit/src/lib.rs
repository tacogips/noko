//! Independent cutover completeness predicates and source inventory adapters.
use noko_workspace_hack as _;

mod cli;
mod connections;
pub mod evidence;
mod inventory;
pub mod io;
pub mod ledger;
pub mod live;
pub mod matrix;
mod model;
mod routes;
#[cfg(any(test, feature = "test-support"))]
#[doc(hidden)]
pub mod test_support;
pub mod wire;
pub use io::{
    AuditError, AuditReport, GateEvidence, Ledgers, PinnedTrees, audit, audit_with_evidence,
    extract_required_defect_ids, extract_required_ids,
};
pub use model::*;

pub use evidence::EvidenceInputs;
