//! Raw Turso connections for integration-test fixtures.
#![allow(dead_code)]
use noko_sqlitex::turso::{Connection, Database, SqliteOptions, SqlitexError};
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

    /// Open or create a session-store file registered as a live in-process
    /// handle, so exclusive scrubbing defers while the fixture is held.
    pub fn open(path: impl AsRef<Path>) -> Result<Self, SqlitexError> {
        noko_store_sqlite::schema::open_live_writable(path.as_ref()).map(Self)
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
