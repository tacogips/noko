//! Production adapter for planning and applying SQLite compaction.
use serde::Serialize;
use std::{
    collections::BTreeSet,
    path::{Path, PathBuf},
};

/// One existing store and its estimated reclaimable bytes.
#[derive(Debug, Serialize)]
pub struct StorePlan {
    pub path: PathBuf,
    pub bytes: u64,
    pub reclaimable_bytes: u64,
    /// Total pages in the database.
    pub page_count: u64,
    /// Pages currently available for reclamation.
    pub freelist_count: u64,
}

/// Size of a store before and after compaction.
#[derive(Debug, Serialize)]
pub struct StoreResult {
    pub path: PathBuf,
    pub bytes_before: u64,
    pub bytes_after: u64,
}

/// Inspect SQLite files under the given roots without following symbolic links.
pub fn plan(roots: &[PathBuf]) -> Result<Vec<StorePlan>, String> {
    let mut paths = BTreeSet::new();
    for root in roots {
        match std::fs::symlink_metadata(root) {
            Ok(metadata) if !metadata.file_type().is_symlink() => {
                let canonical = root.canonicalize().map_err(|e| e.to_string())?;
                collect(&canonical, &mut paths)?;
            }
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.to_string()),
        }
    }
    paths
        .into_iter()
        .map(|path| {
            let bytes = std::fs::metadata(&path).map_err(|e| e.to_string())?.len();
            let (page_count, freelist_count, page_size) =
                noko_store_sqlite::compact::page_stats(&path)
                    .map_err(|e| format!("{}: {e}", path.display()))?;
            let reclaimable_bytes = freelist_count.saturating_mul(page_size);
            Ok(StorePlan {
                path,
                bytes,
                reclaimable_bytes,
                page_count,
                freelist_count,
            })
        })
        .collect()
}

fn collect(path: &Path, paths: &mut BTreeSet<PathBuf>) -> Result<(), String> {
    let metadata = match std::fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e.to_string()),
    };
    if metadata.file_type().is_symlink() {
        return Ok(());
    }
    if metadata.is_dir() {
        for entry in std::fs::read_dir(path).map_err(|e| e.to_string())? {
            collect(&entry.map_err(|e| e.to_string())?.path(), paths)?;
        }
    } else if metadata.is_file() && path.extension().is_some_and(|ext| ext == "sqlite") {
        paths.insert(path.to_path_buf());
    }
    Ok(())
}

/// Vacuum the planned stores and report their actual sizes.
pub fn apply(stores: &[StorePlan], allow_live_vacuum: bool) -> Result<Vec<StoreResult>, String> {
    stores
        .iter()
        .map(|store| {
            let bytes_before = std::fs::metadata(&store.path)
                .map_err(|e| e.to_string())?
                .len();
            noko_store_sqlite::compact::vacuum(&store.path, allow_live_vacuum)
                .map_err(|e| format!("{}: {e}", store.path.display()))?;
            let bytes_after = std::fs::metadata(&store.path)
                .map_err(|e| e.to_string())?
                .len();
            Ok(StoreResult {
                path: store.path.clone(),
                bytes_before,
                bytes_after,
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_store_sqlite::schema::open_live_writable;

    #[test]
    fn plans_without_writing_and_vacuums_deleted_pages() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("data.sqlite");
        let db = open_live_writable(&path).unwrap();
        db.connection()
            .execute_batch(
                "CREATE TABLE data (value BLOB); INSERT INTO data VALUES (zeroblob(524288));",
            )
            .unwrap();
        // Move the payload pages into the main file before freeing them.
        db.connection()
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", (), |row| {
                row.get::<_, i64>(0)
            })
            .unwrap();
        db.connection().execute_batch("DELETE FROM data;").unwrap();
        db.connection()
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", (), |row| {
                row.get::<_, i64>(0)
            })
            .unwrap();
        drop(db);
        let before = std::fs::metadata(&path).unwrap();
        let stores = plan(&[dir.path().to_path_buf()]).unwrap();
        assert_eq!(stores.len(), 1);
        assert!(stores[0].reclaimable_bytes > 0);
        let after_plan = std::fs::metadata(&path).unwrap();
        assert_eq!(before.len(), after_plan.len());
        assert_eq!(before.modified().unwrap(), after_plan.modified().unwrap());
        let results = apply(&stores, false).unwrap();
        assert!(results[0].bytes_after < results[0].bytes_before);
    }

    #[test]
    fn refuses_active_writer() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("data.sqlite");
        let db = open_live_writable(&path).unwrap();
        db.connection()
            .execute_batch("CREATE TABLE data (value INTEGER); BEGIN IMMEDIATE;")
            .unwrap();
        let stores = plan(&[path]).unwrap();
        assert!(
            apply(&stores, false)
                .unwrap_err()
                .contains("database is in use")
        );
    }
}
