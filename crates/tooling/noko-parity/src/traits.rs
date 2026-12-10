//! Execution and comparison interfaces.
use crate::{CaseEvidence, ParityCase, ParityError, ParityVerdict, PinnedProduct};

/// Executes a case against a pinned product.
pub trait ProductRunner {
    /// Execute the case and capture evidence.
    fn run_case(
        &self,
        target: &PinnedProduct,
        case: &ParityCase,
    ) -> Result<CaseEvidence, ParityError>;
}

/// Compares captured product evidence.
pub trait EvidenceComparator {
    /// Compare both products' evidence for a case.
    fn compare(
        &self,
        case: &ParityCase,
        riela: &CaseEvidence,
        noko: &CaseEvidence,
    ) -> Result<ParityVerdict, ParityError>;
}
