//! Pure routine overlap policies and records.

pub mod error;
pub mod overlap;
pub mod record;

pub use error::RoutineError;
pub use overlap::{
    OverlapDecision, OverlapPolicy, OverlapSettings, OverlapSource, OverlapState, ResolvedOverlap,
    resolve_overlap,
};
pub use record::{RoutineFilter, RoutineRecord, RoutineStatus, record_run_completion};
