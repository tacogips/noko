//! Additive Turso storage facade under construction.
mod error;
#[cfg(unix)]
mod io;
mod row;
mod value;

pub use crate::__noko_turso_params as params;
pub use error::SqlitexError;
#[cfg(unix)]
pub use io::NoFollowIo;
pub use row::{Row, RowIndex};
pub use value::{FromSql, Null, Params, ParamsFromIter, SqlValue, ToSql, Type, params_from_iter};

/// Creates a borrowed positional parameter slice.
#[macro_export]
macro_rules! __noko_turso_params {
    ($($value:expr),* $(,)?) => {
        &[$(&$value as &dyn $crate::turso::ToSql),*] as &[&dyn $crate::turso::ToSql]
    };
}

/// Turso IO types needed to implement facade-compatible IO adapters.
pub mod core {
    pub use ::turso::core::io::{FileId, FileSyncType, SharedWalLockKind, SharedWalMappedRegion};
    pub use ::turso::core::{
        Buffer, Clock, Completion, CompletionError, File, IO, LimboError, MemoryIO,
        MonotonicInstant, OpenFlags, WallClockInstant,
    };
}
