//! Independent cutover completeness predicates and frozen inventory loading.
use noko_workspace_hack as _;

mod cli;
pub mod evidence;
pub mod frozen;
pub mod io;
pub mod ledger;
pub mod live;
pub mod matrix;
mod model;
#[cfg(any(test, feature = "test-support"))]
#[doc(hidden)]
pub mod test_support;
pub mod wire;
pub use frozen::{
    FROZEN_INVENTORY_FILE, FrozenInventory, load_frozen_inventory, parse_frozen_inventory,
};
pub use io::{
    AuditError, AuditReport, GateEvidence, Ledgers, audit, audit_with_evidence,
    extract_required_defect_ids, extract_required_ids, live_noko_ids,
};
pub use model::*;

pub use evidence::EvidenceInputs;
