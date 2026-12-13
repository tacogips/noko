#![forbid(unsafe_code)]
//! Read-only inspection of the published search generation.

use crate::{
    error::{Result, SearchError},
    generation::validate_gen_dir_name,
    indexer::SearchIndex,
};
use noko_sqlitex::turso::{Database, OpenMode, OptionalExtension, SqliteOptions};
use std::{
    collections::BTreeMap,
    fs::File,
    path::{Path, PathBuf},
};
use tantivy::{
    Index, ReloadPolicy, Term, collector::Count, query::TermQuery, schema::IndexRecordOption,
};

/// A snapshot of the active index and its committed source cursors.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct SearchStatus {
    pub initialized: bool,
    pub path: PathBuf,
    pub generation: u64,
    pub schema_version: u32,
    pub analyzer_identity: String,
    pub document_count: u64,
    pub documents_by_kind: BTreeMap<String, u64>,
    pub applied_sequences: BTreeMap<String, u64>,
    pub enrollment_unverified: bool,
}

impl SearchStatus {
    fn empty(path: PathBuf) -> Self {
        Self {
            initialized: false,
            path,
            generation: 0,
            schema_version: 0,
            analyzer_identity: String::new(),
            document_count: 0,
            documents_by_kind: BTreeMap::new(),
            applied_sequences: BTreeMap::new(),
            enrollment_unverified: false,
        }
    }
}

fn has_prior_index_artifacts(path: &Path) -> Result<bool> {
    if !path.try_exists()? {
        return Ok(false);
    }
    if crate::generation::enrollment_loss_marker_exists(path)?
        || path.join("meta.json").try_exists()?
    {
        return Ok(true);
    }
    for entry in std::fs::read_dir(path)? {
        if entry?.file_name().to_string_lossy().starts_with("gen-") {
            return Ok(true);
        }
    }
    Ok(false)
}

impl SearchIndex {
    /// Inspect the currently published generation without changing disk state.
    pub fn status(&self) -> Result<SearchStatus> {
        let app_root = self
            .path()
            .parent()
            .ok_or(SearchError::Invalid("invalid search path"))?;
        Self::inspect_status(app_root)
    }

    /// Inspect an index without creating directories, database files, or locks.
    pub fn inspect_status(app_root: &Path) -> Result<SearchStatus> {
        let path = app_root.join("search-index");
        let db_path = path.join("sync.sqlite");
        if !db_path.try_exists()? {
            if has_prior_index_artifacts(&path)? {
                return Err(SearchError::Invalid("index metadata missing"));
            }
            return Ok(SearchStatus::empty(path));
        }

        // A zero-length file is an unpublished database (Turso cannot open it
        // read-only); it carries no generation metadata.
        if std::fs::symlink_metadata(&db_path)?.len() == 0 {
            if has_prior_index_artifacts(&path)? {
                return Err(SearchError::Invalid("index metadata missing"));
            }
            return Ok(SearchStatus::empty(path));
        }

        // Pin the published directory while holding the lifecycle lock, so a
        // concurrent cutover cannot reclaim it before the reader is opened.
        let lifecycle = File::open(path.join("lifecycle.lock"))?;
        lifecycle.lock_shared()?;
        // Pure-RAM snapshot (or the live in-process database through `query_only`):
        // zero mutation of `sync.sqlite`, no `-tshm` creation, no staging files.
        let db = Database::open(
            &db_path,
            OpenMode::StrictReadOnly,
            &SqliteOptions {
                enable_foreign_keys: false,
                require_jsonb: false,
                ..SqliteOptions::read_only_default()
            },
            Default::default(),
        )?;
        let conn = db.connection();
        conn.execute_batch("BEGIN")?;
        let meta_exists: i64 = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'index_meta')", (), |row| row.get(0))?;
        let meta: Option<(i64, String, bool)> = if meta_exists != 0 {
            conn.query_row(
                "SELECT active_gen, active_dir, enrollment_unverified FROM index_meta WHERE id = 1",
                (),
                |row| Ok((row.get(0)?, row.get(1)?, row.get::<_, i64>(2)? != 0)),
            )
            .optional()?
        } else {
            None
        };
        let (generation, index_path, unverified, reader_pin) = match meta {
            Some((generation, directory, unverified)) => {
                validate_gen_dir_name(&directory)?;
                let generation = u64::try_from(generation)
                    .map_err(|_| SearchError::Invalid("invalid generation"))?;
                let generation_path = path.join(directory);
                let pin = File::open(generation_path.join("reader.lock"))?;
                pin.lock_shared()?;
                (
                    generation,
                    generation_path,
                    unverified || crate::generation::enrollment_loss_marker_exists(&path)?,
                    Some(pin),
                )
            }
            None if path.join("meta.json").try_exists()? => (0, path.clone(), false, None),
            None => {
                if has_prior_index_artifacts(&path)? {
                    return Err(SearchError::Invalid("index metadata missing"));
                }
                return Ok(SearchStatus::empty(path));
            }
        };
        if reader_pin.is_some() {
            lifecycle.unlock()?;
        }

        let mut applied_sequences = BTreeMap::new();
        let mut schema_version = 0;
        let mut analyzer_identity = String::new();
        let mut statement = conn.prepare("SELECT source, applied_seq, schema_version, analyzer_identity FROM sync_state ORDER BY source")?;
        let mut rows = statement.query(())?;
        while let Some(row) = rows.next()? {
            let source: String = row.get(0)?;
            let sequence: i64 = row.get(1)?;
            let sequence =
                u64::try_from(sequence).map_err(|_| SearchError::Invalid("invalid sequence"))?;
            if source == "tasks" {
                schema_version = row.get(2)?;
                analyzer_identity = row.get(3)?;
            }
            applied_sequences.insert(source, sequence);
        }
        let index = Index::open_in_dir(&index_path)?;
        let reader: tantivy::IndexReader = index
            .reader_builder()
            .reload_policy(ReloadPolicy::Manual)
            .try_into()?;
        let searcher = reader.searcher();
        let kind = index
            .schema()
            .get_field("kind")
            .map_err(|_| SearchError::Invalid("missing kind field"))?;
        let mut documents_by_kind = BTreeMap::new();
        for name in ["item", "note", "memory"] {
            let query = TermQuery::new(Term::from_field_text(kind, name), IndexRecordOption::Basic);
            let count = searcher.search(&query, &Count)?;
            if count != 0 {
                documents_by_kind.insert(name.to_owned(), count as u64);
            }
        }
        let document_count = searcher.num_docs();
        drop(rows);
        drop(statement);
        conn.execute_batch("COMMIT")?;
        drop(db);
        drop(searcher);
        drop(reader);
        drop(index);
        drop(reader_pin);
        Ok(SearchStatus {
            initialized: true,
            path,
            generation,
            schema_version,
            analyzer_identity,
            document_count,
            documents_by_kind,
            applied_sequences,
            enrollment_unverified: unverified,
        })
    }
}

#[cfg(test)]
mod tests {
    use crate::indexer::SearchIndex;

    #[test]
    fn inspect_status_does_not_initialize_missing_or_empty_index() {
        let root = tempfile::tempdir().unwrap();
        let index_path = root.path().join("search-index");
        let absent = SearchIndex::inspect_status(root.path()).unwrap();
        assert!(!absent.initialized);
        assert!(!index_path.exists());
        std::fs::create_dir(&index_path).unwrap();
        let empty = SearchIndex::inspect_status(root.path()).unwrap();
        assert!(!empty.initialized);
        assert_eq!(std::fs::read_dir(index_path).unwrap().count(), 0);
    }
    #[test]
    fn inspect_status_reports_missing_generation_metadata_and_marker() {
        use crate::error::SearchError;
        for marker in [false, true] {
            let root = tempfile::tempdir().unwrap();
            let canonical = root.path().canonicalize().unwrap();
            let path = canonical.join("search-index");
            drop(SearchIndex::open(&canonical).unwrap());
            if marker {
                std::fs::write(path.join("enrollment-unverified"), b"unverified").unwrap();
                assert!(
                    SearchIndex::inspect_status(&canonical)
                        .unwrap()
                        .enrollment_unverified
                );
            }
            std::fs::remove_file(path.join("sync.sqlite")).unwrap();
            let result = SearchIndex::inspect_status(&canonical);
            assert!(
                matches!(result, Err(SearchError::Invalid("index metadata missing"))),
                "{result:?}"
            );
            for suffix in ["sync.sqlite-wal", "sync.sqlite-shm", "sync.sqlite-tshm"] {
                let file = path.join(suffix);
                if file.exists() {
                    std::fs::remove_file(file).unwrap();
                }
            }
            let db = noko_sqlitex::turso::Database::open(
                &path.join("sync.sqlite"),
                noko_sqlitex::turso::OpenMode::ReadWriteCreate,
                &noko_sqlitex::turso::SqliteOptions {
                    require_jsonb: false,
                    ..noko_sqlitex::turso::SqliteOptions::default()
                },
                Default::default(),
            )
            .unwrap();
            db.connection()
                .pragma_update(None, "user_version", 1_u32)
                .unwrap();
            drop(db);
            let result = SearchIndex::inspect_status(&canonical);
            assert!(
                matches!(result, Err(SearchError::Invalid("index metadata missing"))),
                "{result:?}"
            );
        }
        let root = tempfile::tempdir().unwrap();
        let canonical = root.path().canonicalize().unwrap();
        let path = canonical.join("search-index");
        std::fs::create_dir(&path).unwrap();
        std::fs::write(path.join("enrollment-unverified"), b"unverified").unwrap();
        assert!(matches!(
            SearchIndex::inspect_status(&canonical),
            Err(SearchError::Invalid("index metadata missing"))
        ));
        std::fs::write(path.join("lifecycle.lock"), b"").unwrap();
        // An empty (never initialized) database file carries no metadata.
        std::fs::write(path.join("sync.sqlite"), b"").unwrap();
        assert!(matches!(
            SearchIndex::inspect_status(&canonical),
            Err(SearchError::Invalid("index metadata missing"))
        ));
    }
}
