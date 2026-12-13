//! Additive Turso storage facade under construction.
mod cancel;
mod conn;
mod error;
#[cfg(unix)]
mod gate;
#[cfg(unix)]
mod header;
#[cfg(unix)]
mod io;
mod migrate;
#[cfg(unix)]
mod open;
mod options;
mod probe;
mod row;
#[cfg(unix)]
mod snapshot;
mod stmt;
mod value;

pub use crate::__noko_turso_params as params;
pub use conn::{Connection, Database, TransactionBehavior, Txn};
pub use error::{OptionalExtension, SqlitexError};
#[cfg(unix)]
pub use header::{HEADER_LEN, StoreHeader, refused};
#[cfg(unix)]
pub use io::NoFollowIo;
pub use migrate::{Migration, MigrationReport, Migrator};
pub use options::{AfterOpen, HeaderAdmission, OpenMode, SqliteOptions};
pub use probe::{probe_features, probe_wal, verify_features};
pub use row::{Row, RowIndex};
#[cfg(unix)]
pub use snapshot::{MemoryReadSnapshot, ReadOnlyMemorySnapshotIo};
pub use stmt::{CachedStatement, MappedRows, Rows, Statement};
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
        Buffer, Clock, Completion, CompletionError, DatabaseOpts, File, IO, LimboError, MemoryIO,
        MonotonicInstant, OpenFlags, OpenOptions, SqliteDialect, StepResult, WallClockInstant,
    };
}
