//! Raw Turso connections for integration-test fixtures.
#![allow(dead_code)]
use noko_sqlitex::turso::{Connection, Database, OpenMode, SqliteOptions, SqlitexError};
use std::ops::{Deref, DerefMut};
use std::path::Path;
use tokio_util::sync::CancellationToken;

/// An owned test database that dereferences to its connection.
pub struct TestDb(Database);

impl TestDb {
    /// Open a private in-memory database.
    pub fn open_in_memory() -> Result<Self, SqlitexError> {
        let options = SqliteOptions {
            enable_wal: false,
            multiprocess_wal: false,
            ..SqliteOptions::default()
        };
        Database::open_in_memory(&options, CancellationToken::new()).map(Self)
    }

    /// Open or create a file database with the default multi-process options.
    pub fn open(path: impl AsRef<Path>) -> Result<Self, SqlitexError> {
        Database::open(
            path.as_ref(),
            OpenMode::ReadWriteCreate,
            &SqliteOptions::default(),
            CancellationToken::new(),
        )
        .map(Self)
    }
}

impl Deref for TestDb {
    type Target = Connection;

    fn deref(&self) -> &Connection {
        self.0.connection()
    }
}

impl DerefMut for TestDb {
    fn deref_mut(&mut self) -> &mut Connection {
        self.0.connection_mut()
    }
}
