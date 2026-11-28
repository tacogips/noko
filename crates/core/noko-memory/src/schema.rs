//! Memory database schema initialization.
use rusqlite::Connection;

/// Create a new version-seven schema inside an existing transaction.
pub(crate) fn create(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch("CREATE TABLE memory_metadata (id TEXT PRIMARY KEY NOT NULL, data TEXT NOT NULL);
        CREATE TABLE memory_entries (id INTEGER PRIMARY KEY, workflow_id TEXT NOT NULL, data TEXT NOT NULL);
        CREATE TABLE memory_entry_references (entry_id INTEGER NOT NULL REFERENCES memory_entries(id), referenced_at TEXT NOT NULL);
        PRAGMA user_version=7;")
}
