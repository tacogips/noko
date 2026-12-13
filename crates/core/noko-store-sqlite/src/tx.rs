//! Borrowed caller-owned Turso transactions.
use noko_sqlitex::turso::{Connection, Txn};

/// A view of a caller-owned transaction; dropping this view never commits it.
pub struct Tx<'a> {
    conn: &'a Connection,
}

impl<'a> Tx<'a> {
    /// Borrow an existing transaction without changing its lifetime or state.
    #[must_use]
    pub fn new(tx: &'a Txn<'_>) -> Self {
        Self {
            conn: tx.connection(),
        }
    }

    /// Borrow a connection only while it is inside a caller-owned transaction.
    pub fn from_connection(conn: &'a Connection) -> Result<Self, noko_session::StoreError> {
        if conn.is_autocommit() {
            return Err(noko_session::StoreError::Backend(
                "transaction required".into(),
            ));
        }
        Ok(Self { conn })
    }

    /// Access the transaction connection for store operations.
    #[must_use]
    pub fn connection(&self) -> &Connection {
        self.conn
    }
}
