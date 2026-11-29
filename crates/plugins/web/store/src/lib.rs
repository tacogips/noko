#![forbid(unsafe_code)]
//! Persistent strategy revisions and execution statistics.

use std::path::Path;

use noko_sqlitex::{Database, OpenMode, SqliteOptions};
use rusqlite::{OptionalExtension, params};
use tokio_util::sync::CancellationToken;

/// Persistent strategy storage using a WAL database with foreign keys enabled.
pub struct StrategyStore {
    db: Database,
}

/// The current revision and counters for a strategy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StrategyRecord {
    pub name: String,
    pub version: i64,
    pub rules: String,
    pub successes: i64,
    pub failures: i64,
}

impl StrategyStore {
    /// Open a persistent strategy store at the supplied path.
    pub fn open(path: &Path) -> Result<Self, noko_sqlitex::SqlitexError> {
        let options = SqliteOptions {
            require_jsonb: false,
            require_fts5: false,
            ..SqliteOptions::default()
        };
        let db = Database::open(
            path,
            OpenMode::ReadWriteCreate,
            &options,
            CancellationToken::new(),
        )?;
        db.connection().execute_batch(
            "CREATE TABLE IF NOT EXISTS strategies (name TEXT PRIMARY KEY, version INTEGER NOT NULL, successes INTEGER NOT NULL DEFAULT 0, failures INTEGER NOT NULL DEFAULT 0);
             CREATE TABLE IF NOT EXISTS revisions (name TEXT NOT NULL REFERENCES strategies(name) ON DELETE CASCADE, version INTEGER NOT NULL, rules TEXT NOT NULL, PRIMARY KEY(name, version));"
        )?;
        Ok(Self { db })
    }

    /// Insert a new revision and return its incremented version.
    pub fn save(&mut self, name: &str, rules: &str) -> rusqlite::Result<i64> {
        let tx = self.db.connection_mut().transaction()?;
        tx.execute("INSERT INTO strategies(name, version) VALUES(?1, 1) ON CONFLICT(name) DO UPDATE SET version = version + 1", [name])?;
        let version: i64 = tx.query_row(
            "SELECT version FROM strategies WHERE name = ?1",
            [name],
            |row| row.get(0),
        )?;
        tx.execute(
            "INSERT INTO revisions(name, version, rules) VALUES(?1, ?2, ?3)",
            params![name, version, rules],
        )?;
        tx.commit()?;
        Ok(version)
    }

    /// Get the current revision of a named strategy.
    pub fn get(&self, name: &str) -> rusqlite::Result<Option<StrategyRecord>> {
        self.db.connection().query_row(
            "SELECT s.name, s.version, r.rules, s.successes, s.failures FROM strategies s JOIN revisions r ON r.name = s.name AND r.version = s.version WHERE s.name = ?1",
            [name], |row| Ok(StrategyRecord { name: row.get(0)?, version: row.get(1)?, rules: row.get(2)?, successes: row.get(3)?, failures: row.get(4)? }),
        ).optional()
    }

    /// List strategy names in stable order.
    pub fn list(&self) -> rusqlite::Result<Vec<String>> {
        let mut statement = self
            .db
            .connection()
            .prepare("SELECT name FROM strategies ORDER BY name")?;
        statement.query_map([], |row| row.get(0))?.collect()
    }

    /// Read a previously saved revision.
    pub fn revision(&self, name: &str, version: i64) -> rusqlite::Result<Option<String>> {
        self.db
            .connection()
            .query_row(
                "SELECT rules FROM revisions WHERE name = ?1 AND version = ?2",
                params![name, version],
                |row| row.get(0),
            )
            .optional()
    }

    /// Record the result of an execution. Returns whether the strategy existed.
    pub fn record_result(&self, name: &str, success: bool) -> rusqlite::Result<bool> {
        let sql = if success {
            "UPDATE strategies SET successes = successes + 1 WHERE name = ?1"
        } else {
            "UPDATE strategies SET failures = failures + 1 WHERE name = ?1"
        };
        Ok(self.db.connection().execute(sql, [name])? != 0)
    }

    /// Delete a strategy and its revisions.
    pub fn delete(&self, name: &str) -> rusqlite::Result<bool> {
        Ok(self
            .db
            .connection()
            .execute("DELETE FROM strategies WHERE name = ?1", [name])?
            != 0)
    }
}

#[cfg(test)]
mod tests {
    use super::StrategyStore;

    #[test]
    fn revisions_and_counts_survive_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir
            .path()
            .canonicalize()
            .unwrap()
            .join("strategies.sqlite3");
        {
            let mut store = StrategyStore::open(&path).unwrap();
            assert_eq!(store.save("feed", "first").unwrap(), 1);
            assert_eq!(store.save("feed", "second").unwrap(), 2);
            assert!(store.record_result("feed", true).unwrap());
            assert!(store.record_result("feed", false).unwrap());
        }
        let store = StrategyStore::open(&path).unwrap();
        let record = store.get("feed").unwrap().unwrap();
        assert_eq!(
            (
                record.version,
                record.rules.as_str(),
                record.successes,
                record.failures
            ),
            (2, "second", 1, 1)
        );
        assert_eq!(store.list().unwrap(), ["feed"]);
        assert_eq!(store.revision("feed", 1).unwrap().as_deref(), Some("first"));
        assert!(store.delete("feed").unwrap());
        assert_eq!(store.get("feed").unwrap(), None);
    }
}
