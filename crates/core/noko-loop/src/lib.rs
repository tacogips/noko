//! Pure loop policy and convergence engines.
//!
//! The runtime semantics (convergence, gate visits, guard routing, terminal
//! corridor, reserve and budget) follow Riela `1ef4e014`.
#![forbid(unsafe_code)]
pub mod budget;
pub mod convergence;
pub mod corridor;
pub mod gate;
pub mod gate_visit;
pub mod policy;
pub mod supporting;
pub use noko_workflow::loop_evidence::{
    BlockingFinding, EvidenceManifest, GateDecision, GateResult, RecoveryLineage, ResidualRisk,
    SeverityCounts,
};
pub use noko_workflow::loop_model::{
    AcceptWhen, Budget, BusyAction, Concurrency, Convergence, EvidenceRequirement, Gate, Metadata,
    Notifications, Policies, SelfEvolution, StepMetadata, StepRole, ViolationAction,
};
pub use noko_workflow::review_finding::ReviewFinding;
