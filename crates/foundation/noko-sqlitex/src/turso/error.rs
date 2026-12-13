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

    pub fn is_read_only(&self) -> bool {
        matches!(self, Self::ReadOnly)
    }
}

impl From<::turso::core::LimboError> for SqlitexError {
    fn from(error: ::turso::core::LimboError) -> Self {
        use ::turso::core::LimboError;
        match error {
            LimboError::Busy | LimboError::BusySnapshot | LimboError::StatementsInProgress(_) => {
                Self::Busy
            }
            LimboError::TableLocked => Self::Locked,
            LimboError::Constraint(message) | LimboError::ForeignKeyConstraint(message) => {
                Self::Constraint(message)
            }
            LimboError::ReadOnly => Self::ReadOnly,
            LimboError::Interrupt => Self::Cancelled,
            other => Self::Driver(other.to_string()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::SqlitexError;
    use ::turso::core::LimboError;

    #[test]
    fn classifies_driver_errors() {
        assert!(SqlitexError::from(LimboError::Busy).is_busy());
        assert!(SqlitexError::from(LimboError::TableLocked).is_busy());
        assert!(SqlitexError::from(LimboError::Constraint("unique".into())).is_constraint());
        assert!(SqlitexError::from(LimboError::ReadOnly).is_read_only());
        assert!(matches!(
            SqlitexError::from(LimboError::Interrupt),
            SqlitexError::Cancelled
        ));
    }
}
