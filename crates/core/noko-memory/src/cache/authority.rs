//! Durable, non-evictable bindings held in an admitted host-state database.
use super::{CacheError, admission};
use rusqlite::{OptionalExtension, params};
use std::{
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

/// A binding database tied to the identity of a trusted owner directory.
pub struct BindingStore {
    root: PathBuf,
    identity: noko_fsafe::Identity,
}

impl BindingStore {
    /// Bind to the identity of an existing host-pinned directory.
    pub fn new(root: &Path, identity: noko_fsafe::Identity) -> Self {
        Self {
            root: root.to_owned(),
            identity,
        }
    }

    fn transaction<T>(
        &self,
        operation: impl Fn(&rusqlite::Transaction<'_>) -> Result<T, CacheError>,
    ) -> Result<T, CacheError> {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let result = admission::execute(
                &self.root,
                &self.root.join("media-bindings.cache.sqlite"),
                None,
                false,
                Some(self.identity),
                |tx| {
                    tx.execute_batch("CREATE TABLE IF NOT EXISTS durable_bindings (scope TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY(scope,key));")?;
                    operation(tx)
                },
            );
            match result {
                Err(CacheError::Busy) if Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(10))
                }
                other => return other,
            }
        }
    }

    /// Read a bounded exact-scoped binding.
    pub fn get(
        &self,
        scope: &str,
        key: &str,
        max_bytes: usize,
    ) -> Result<Option<serde_json::Value>, CacheError> {
        Self::validate(scope, key)?;
        let limit = i64::try_from(max_bytes).map_err(|_| CacheError::Oversized)?;
        self.transaction(|tx| {
            let value: Option<Option<String>> = tx.query_row(
                "SELECT CASE WHEN length(CAST(key AS BLOB))+length(CAST(value AS BLOB)) <= ?3 THEN value END FROM durable_bindings WHERE scope=?1 AND key=?2",
                params![scope, key, limit], |row| row.get(0)).optional()?;
            value.map(|v| serde_json::from_str(&v.ok_or(CacheError::Oversized)?).map_err(CacheError::from)).transpose()
        })
    }

    /// Insert only if absent; a successful transaction is the publication point.
    pub fn insert_if_absent(
        &self,
        scope: &str,
        key: &str,
        value: &serde_json::Value,
        max_bytes: usize,
    ) -> Result<bool, CacheError> {
        Self::validate(scope, key)?;
        let value = serde_json::to_string(value)?;
        if key.len().saturating_add(value.len()) > max_bytes {
            return Err(CacheError::Oversized);
        }
        self.transaction(|tx| {
            Ok(tx.execute(
                "INSERT OR IGNORE INTO durable_bindings(scope,key,value) VALUES(?1,?2,?3)",
                params![scope, key, value],
            )? == 1)
        })
    }

    fn validate(scope: &str, key: &str) -> Result<(), CacheError> {
        if scope.len() > 512 || key.len() > 1024 {
            return Err(CacheError::Invalid("binding key"));
        }
        Ok(())
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn durable_bindings_reopen_and_isolate_owners() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let pinned = noko_fsafe::Root::open(&root, true, None).unwrap();
        let store = BindingStore::new(&root, pinned.identity());
        let value = serde_json::json!({"artifact": "synthetic"});
        assert!(
            store
                .insert_if_absent("owner-a", "key", &value, 8192)
                .unwrap()
        );
        assert!(
            !store
                .insert_if_absent("owner-a", "key", &serde_json::json!({"other": true}), 8192)
                .unwrap()
        );
        drop(store);
        let reopened = BindingStore::new(&root, pinned.identity());
        assert_eq!(reopened.get("owner-a", "key", 8192).unwrap(), Some(value));
        assert_eq!(reopened.get("owner-b", "key", 8192).unwrap(), None);
    }
}
