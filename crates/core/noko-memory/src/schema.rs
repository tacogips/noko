//! Memory database schema initialization.
use rusqlite::Connection;

/// Create a new version-eight schema inside an existing transaction.
pub(crate) fn create(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch("CREATE TABLE memory_metadata (id TEXT PRIMARY KEY NOT NULL, data TEXT NOT NULL);
        CREATE TABLE memory_entries (id INTEGER PRIMARY KEY, workflow_id TEXT NOT NULL, data TEXT NOT NULL);
        CREATE TABLE memory_entry_references (entry_id INTEGER NOT NULL REFERENCES memory_entries(id), referenced_at TEXT NOT NULL);
        CREATE TABLE memory_record_versions (record_id INTEGER NOT NULL, version INTEGER NOT NULL, parent_version INTEGER, record_json TEXT NOT NULL, PRIMARY KEY(record_id,version));
        CREATE TABLE memory_record_version_state (record_id INTEGER PRIMARY KEY, current_version INTEGER NOT NULL, revision INTEGER NOT NULL, last_version INTEGER NOT NULL);
        PRAGMA user_version=8;")
}
