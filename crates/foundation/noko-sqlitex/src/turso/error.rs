//! Errors exposed by the additive Turso facade.
use std::path::PathBuf;

/// Failure while opening or using a Turso database.
#[derive(Debug, thiserror::Error)]
pub enum SqlitexError {
    #[error("symlink rejected: {0:?}")]
    SymlinkRejected(PathBuf),
    #[error("database file replaced: {0:?}")]
    FileReplaced(PathBuf),
    #[error("invalid database options: {0}")]
    InvalidOptions(String),
    #[error("database is busy")]
    Busy,
    #[error("database is locked")]
    Locked,
    #[error("constraint violation: {0}")]
    Constraint(String),
    #[error("database is read-only")]
    ReadOnly,
    #[error("cannot open database: {0}")]
    CantOpen(String),
    #[error("schema changed; retry the transaction")]
    SchemaChanged,
    #[error("operation cancelled")]
    Cancelled,
    #[error("schema version {found} exceeds supported version {max_supported}")]
    FutureSchemaVersion { found: u32, max_supported: u32 },
    #[error("schema version {found} cannot migrate; minimum supported is {min_supported}")]
    UnmigratableSchemaVersion { found: u32, min_supported: u32 },
    #[error("query returned no rows")]
    QueryReturnedNoRows,
    #[error("invalid query: {0}")]
    InvalidQuery(String),
    #[error("column conversion failed: {0}")]
    FromSqlConversionFailure(String),
    #[error("integral value out of range: {0}")]
    IntegralValueOutOfRange(i64),
    #[error("missing Turso feature: {0}")]
    MissingFeature(&'static str),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error("Turso driver error: {0}")]
    Driver(String),
}

impl SqlitexError {
    pub fn is_busy(&self) -> bool {
        matches!(self, Self::Busy | Self::Locked)
    }

    pub fn is_constraint(&self) -> bool {
        matches!(self, Self::Constraint(_))
    }

    /// Returns whether the operation must be retried after a schema change.
    pub fn is_schema_changed(&self) -> bool {
        matches!(self, Self::SchemaChanged)
    }

    pub fn is_read_only(&self) -> bool {
        matches!(self, Self::ReadOnly)
    }
}

/// Converts a missing query row into an optional value.
pub trait OptionalExtension<T> {
    /// Returns `None` when the query returned no rows.
    fn optional(self) -> Result<Option<T>, SqlitexError>;
}

impl<T> OptionalExtension<T> for Result<T, SqlitexError> {
    fn optional(self) -> Result<Option<T>, SqlitexError> {
        match self {
            Ok(value) => Ok(Some(value)),
            Err(SqlitexError::QueryReturnedNoRows) => Ok(None),
            Err(error) => Err(error),
        }
    }
}

impl From<::turso::core::LimboError> for SqlitexError {
    fn from(error: ::turso::core::LimboError) -> Self {
        use ::turso::core::LimboError;
        match error {
            LimboError::Busy | LimboError::BusySnapshot | LimboError::StatementsInProgress(_) => {
                Self::Busy
            }
            LimboError::TableLocked | LimboError::LockingError(_) => Self::Locked,
            LimboError::Constraint(message) | LimboError::ForeignKeyConstraint(message) => {
                Self::Constraint(message)
            }
            LimboError::ReadOnly => Self::ReadOnly,
            LimboError::Interrupt => Self::Cancelled,
            LimboError::SchemaUpdated => Self::SchemaChanged,
            other => Self::Driver(other.to_string()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::SqlitexError;
    use ::turso::core::LimboError;

    #[test]
    fn optional_preserves_values_and_non_missing_errors() {
        use super::OptionalExtension;

        assert!(matches!(Ok::<_, SqlitexError>(7).optional(), Ok(Some(7))));
        assert!(matches!(
            Err::<i32, _>(SqlitexError::QueryReturnedNoRows).optional(),
            Ok(None)
        ));
        assert!(matches!(
            Err::<i32, _>(SqlitexError::Busy).optional(),
            Err(SqlitexError::Busy)
        ));
    }

    #[test]
    fn classifies_driver_errors() {
        assert!(SqlitexError::from(LimboError::Busy).is_busy());
        assert!(SqlitexError::from(LimboError::TableLocked).is_busy());
        let locking = SqlitexError::from(LimboError::LockingError("contended".into()));
        assert!(matches!(locking, SqlitexError::Locked));
        assert!(locking.is_busy());
        assert!(SqlitexError::from(LimboError::Constraint("unique".into())).is_constraint());
        assert!(SqlitexError::from(LimboError::ReadOnly).is_read_only());
        assert!(matches!(
            SqlitexError::from(LimboError::SchemaUpdated),
            SqlitexError::SchemaChanged
        ));
        assert!(SqlitexError::from(LimboError::SchemaUpdated).is_schema_changed());
        assert!(matches!(
            SqlitexError::from(LimboError::Interrupt),
            SqlitexError::Cancelled
        ));
    }
}
