#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks;

mod backend;
mod commit;
mod layout;
mod listing;
pub use backend::{FileIdentity, PosixBackend};
pub use layout::Mapper;
mod recovery;
pub use commit::{
    CrashPoint, FaultInjector, NoopTraceHook, PosixCommitOps, SyncEvent, SyncTraceHook,
};
pub use recovery::RecoverPendingCommits;
