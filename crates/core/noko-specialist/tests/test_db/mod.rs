//! Private on-disk Turso databases for integration-test fixtures.
#![allow(dead_code)]
use noko_sqlitex::turso::{Connection, Database};
use std::ops::{Deref, DerefMut};
use std::os::unix::fs::PermissionsExt;

/// A fresh admitted store in a private temporary root; dereferences to its connection.
pub struct TestDb {
    db: Database,
    _root: tempfile::TempDir,
}

impl TestDb {
    /// Open a fresh private database (stands in for an in-memory connection).
    pub fn open_in_memory() -> Result<Self, noko_session::store::StoreError> {
        let root = tempfile::tempdir().expect("temporary root");
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))
            .expect("private root");
        let path = root.path().canonicalize().expect("resolved root");
        let db = noko_store_sqlite::schema::open(&path)?;
        Ok(Self { db, _root: root })
    }
}

impl Deref for TestDb {
    type Target = Connection;

    fn deref(&self) -> &Connection {
        self.db.connection()
    }
}

impl DerefMut for TestDb {
    fn deref_mut(&mut self) -> &mut Connection {
        self.db.connection_mut()
    }
}
