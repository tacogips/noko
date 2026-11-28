//! Borrowed caller-owned SQLite transactions.
use rusqlite::{Connection, Transaction};

/// A view of a caller-owned transaction; dropping this view never commits it.
pub struct Tx<'a> {
    conn: &'a Connection,
}

impl<'a> Tx<'a> {
    /// Borrow an existing transaction without changing its lifetime or state.
    #[must_use]
    pub fn new(tx: &'a Transaction<'_>) -> Self {
        Self { conn: tx }
    }

    /// Access the transaction connection for store operations.
    #[must_use]
    pub fn connection(&self) -> &Connection {
        self.conn
    }
}
