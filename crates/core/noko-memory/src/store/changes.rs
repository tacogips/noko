#![forbid(unsafe_code)]
//! Memory indexing change feed and hydration helpers.
use super::{EntryId, MemoryEntry, MemoryError, MemoryId, MemoryStore};
use ring::rand::{SecureRandom, SystemRandom};
use rusqlite::{
    Connection, OpenFlags, OptionalExtension, Transaction, TransactionBehavior, params,
};
use serde_json::Value;
use std::path::{Component, Path, PathBuf};

/// Type of mutation in the memory feed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum MemoryChangeOp {
    Upsert,
    Delete,
}
/// One ordered memory mutation.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct MemoryChange {
    pub seq: u64,
    pub memory_id: MemoryId,
    pub entry_id: EntryId,
    pub op: MemoryChangeOp,
    pub at: String,
}
/// Live data for one memory entry.
#[derive(Clone, Debug, PartialEq)]
pub struct MemoryEntryRecord {
    pub entry_id: EntryId,
    pub workflow_id: String,
    pub canonical_data: String,
    pub data: Value,
}

/// Database incarnation and its ordered changes with their live records.
pub type MemoryFeedBatch = (String, Vec<(MemoryChange, Option<MemoryEntryRecord>)>);

pub(super) fn generate_instance_id() -> Result<String, MemoryError> {
    let mut bytes = [0u8; 16];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| MemoryError::Query("random source failed".into()))?;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let mut result = String::with_capacity(32);
    const HEX: &[u8; 16] = b"0123456789abcdef";
    for b in bytes {
        result.push(char::from(HEX[usize::from(b >> 4)]));
        result.push(char::from(HEX[usize::from(b & 15)]));
    }
    Ok(result)
}
pub(super) fn migrate_v8_to_v9(tx: &Transaction<'_>) -> Result<(), MemoryError> {
    tx.execute_batch("CREATE TABLE memory_change_log (seq INTEGER PRIMARY KEY AUTOINCREMENT, entry_id INTEGER NOT NULL, op TEXT NOT NULL, at TEXT NOT NULL); CREATE TABLE memory_store_meta (id INTEGER PRIMARY KEY CHECK(id=1), instance_id TEXT NOT NULL);")?;
    tx.execute(
        "INSERT INTO memory_store_meta(id,instance_id) VALUES(1,?1)",
        [generate_instance_id()?],
    )?;
    tx.execute_batch("INSERT INTO memory_change_log(entry_id,op,at) SELECT id,'upsert','' FROM memory_entries ORDER BY id; PRAGMA user_version=9;")?;
    Ok(())
}
pub(super) fn append(
    tx: &Transaction<'_>,
    id: EntryId,
    op: MemoryChangeOp,
    at: &str,
) -> Result<(), MemoryError> {
    let op = match op {
        MemoryChangeOp::Upsert => "upsert",
        MemoryChangeOp::Delete => "delete",
    };
    tx.execute(
        "INSERT INTO memory_change_log(entry_id,op,at) VALUES(?1,?2,?3)",
        params![id, op, at],
    )?;
    Ok(())
}
pub(super) fn admit_memory_db(path: &Path) -> Result<bool, MemoryError> {
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )?;
    conn.busy_timeout(std::time::Duration::from_millis(5_000))?;
    let app: i64 = conn.pragma_query_value(None, "application_id", |r| r.get(0))?;
    let version: i64 = conn.pragma_query_value(None, "user_version", |r| r.get(0))?;
    let has_entries: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='memory_entries')",
        [],
        |r| r.get(0),
    )?;
    if app != 0 {
        return Ok(false);
    }
    if has_entries && version > 9 {
        return Err(MemoryError::UnsupportedSchema(version));
    }
    if !has_entries && version == 0 {
        return Ok(false);
    }
    if has_entries && (7..=9).contains(&version) {
        return Ok(true);
    }
    Err(MemoryError::UnsupportedSchema(version))
}

#[cfg(unix)]
fn verify_child_identity(path: &Path, identity: noko_fsafe::Identity) -> Result<(), MemoryError> {
    use std::os::unix::fs::MetadataExt;
    let metadata = std::fs::symlink_metadata(path)?;
    if !metadata.file_type().is_file()
        || metadata.dev() != identity.dev
        || metadata.ino() != identity.ino
    {
        return Err(std::io::Error::other("memory database changed during discovery").into());
    }
    Ok(())
}
#[cfg(not(unix))]
fn verify_child_identity(_path: &Path, _identity: noko_fsafe::Identity) -> Result<(), MemoryError> {
    Err(std::io::Error::other("pinned discovery unsupported").into())
}

impl MemoryStore<'_> {
    /// Root directory, without creating it.
    #[must_use]
    pub fn root(&self) -> &Path {
        &self.root
    }
    /// Whether the root exists, without creating it.
    pub fn root_exists(&self) -> Result<bool, MemoryError> {
        match std::fs::symlink_metadata(&self.root) {
            Ok(m) if m.file_type().is_symlink() => {
                Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "symlink root").into())
            }
            Ok(m) if m.is_dir() => Ok(true),
            Ok(_) => Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "non-directory root",
            )
            .into()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
            Err(e) => Err(e.into()),
        }
    }
    /// Stable identity for the root, including a not-yet-created tail.
    pub fn source_id(&self) -> Result<String, MemoryError> {
        let absolute = if self.root.is_absolute() {
            self.root.clone()
        } else {
            std::env::current_dir()?.join(&self.root)
        };
        let mut built = PathBuf::new();
        let mut missing = false;
        for part in absolute.components() {
            match part {
                Component::ParentDir => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidInput,
                        "parent directory in root",
                    )
                    .into());
                }
                Component::CurDir => {}
                _ => {
                    built.push(part.as_os_str());
                    if !missing {
                        match std::fs::symlink_metadata(&built) {
                            Ok(m) if m.file_type().is_symlink() => {
                                return Err(std::io::Error::new(
                                    std::io::ErrorKind::InvalidInput,
                                    "symlink in root",
                                )
                                .into());
                            }
                            Ok(m) if m.is_dir() => {}
                            Ok(_) => {
                                return Err(std::io::Error::new(
                                    std::io::ErrorKind::InvalidInput,
                                    "non-directory in root",
                                )
                                .into());
                            }
                            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                                built.pop();
                                built = built.canonicalize()?;
                                built.push(part.as_os_str());
                                missing = true;
                            }
                            Err(e) => return Err(e.into()),
                        }
                    }
                }
            }
        }
        if !missing {
            built = built.canonicalize()?;
        }
        #[cfg(unix)]
        {
            use std::os::unix::ffi::OsStrExt;
            Ok(crate::digest::sha256_hex(built.as_os_str().as_bytes()))
        }
        #[cfg(not(unix))]
        {
            Ok(crate::digest::sha256_hex(
                built.to_string_lossy().as_bytes(),
            ))
        }
    }
    /// Discover valid memory databases without modifying them.
    pub fn list_memory_ids(&self) -> Result<Vec<MemoryId>, MemoryError> {
        Ok(self
            .list_memory_ids_pinned()?
            .map_or_else(Vec::new, |(_, ids)| ids))
    }

    /// Pin the root and discover its memory databases without creating it.
    pub fn list_memory_ids_pinned(
        &self,
    ) -> Result<Option<(noko_fsafe::Root, Vec<MemoryId>)>, MemoryError> {
        let pinned = match noko_fsafe::Root::open(&self.root, true, None) {
            Ok(root) => root,
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                return Ok(None);
            }
            Err(error) => return Err(std::io::Error::other(error).into()),
        };
        let ids = self.list_memory_ids_in_pinned_root(&pinned)?;
        let current =
            noko_fsafe::Root::open(&self.root, true, None).map_err(std::io::Error::other)?;
        if current.identity() != pinned.identity() {
            return Err(std::io::Error::other("memory root changed during discovery").into());
        }
        Ok(Some((pinned, ids)))
    }

    /// Discover databases through the given pinned root descriptor.
    pub fn list_memory_ids_in_pinned_root(
        &self,
        pinned: &noko_fsafe::Root,
    ) -> Result<Vec<MemoryId>, MemoryError> {
        pinned.require_identity().map_err(std::io::Error::other)?;
        let mut ids = Vec::new();
        for name in pinned.names_at("").map_err(std::io::Error::other)? {
            let path = Path::new(&name);
            if path.extension().is_none_or(|e| e != "sqlite") {
                continue;
            }
            let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
                continue;
            };
            let Ok(id) = MemoryId::new(stem) else {
                continue;
            };
            let stat = match pinned.stat_at(&name) {
                Ok(stat) => stat,
                Err(noko_fsafe::FsafeError::Io { source, .. })
                    if source.kind() == std::io::ErrorKind::NotFound =>
                {
                    continue;
                }
                Err(error) => return Err(std::io::Error::other(error).into()),
            };
            if stat.info.kind != noko_fsafe::FileKind::Regular {
                continue;
            }
            let stable = pinned
                .stable_path()
                .map_err(std::io::Error::other)?
                .join(&name);
            verify_child_identity(&stable, stat.info.identity)?;
            let admitted = admit_memory_db(&stable)?;
            verify_child_identity(&stable, stat.info.identity)?;
            if pinned
                .stat_at(&name)
                .map_err(std::io::Error::other)?
                .info
                .identity
                != stat.info.identity
            {
                return Err(
                    std::io::Error::other("memory database changed during discovery").into(),
                );
            }
            if admitted {
                ids.push(id);
            }
        }
        ids.sort_by(|a, b| a.as_str().cmp(b.as_str()));
        Ok(ids)
    }
    /// Read a consistent feed batch from a database beneath a pinned root.
    pub fn read_changes_in_pinned_root(
        &self,
        pinned: &noko_fsafe::Root,
        id: &MemoryId,
        after_seq: u64,
        limit: usize,
    ) -> Result<Option<MemoryFeedBatch>, MemoryError> {
        pinned.require_identity().map_err(std::io::Error::other)?;
        let filename = format!("{}.sqlite", id.as_str());
        let stat = match pinned.stat_at(&filename) {
            Ok(stat) => stat,
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                return Ok(None);
            }
            Err(error) => return Err(std::io::Error::other(error).into()),
        };
        if stat.info.kind != noko_fsafe::FileKind::Regular {
            return Err(std::io::Error::other("memory database is not a regular file").into());
        }
        #[cfg(unix)]
        let _descriptor = pinned
            .open_readonly_descriptor_at_identity(&filename, u64::MAX, stat.info.identity)
            .map_err(std::io::Error::other)?;
        let path = pinned
            .stable_path()
            .map_err(std::io::Error::other)?
            .join(&filename);
        verify_child_identity(&path, stat.info.identity)?;
        let mut conn = Connection::open_with_flags(
            &path,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )?;
        conn.busy_timeout(std::time::Duration::from_millis(5_000))?;
        conn.pragma_update(None, "foreign_keys", true)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let version: i64 = tx.pragma_query_value(None, "user_version", |row| row.get(0))?;
        match version {
            9 => {}
            8 => migrate_v8_to_v9(&tx)?,
            7 => {
                super::records::schema(&tx)?;
                super::history::migrate(&tx, id.as_str())?;
                migrate_v8_to_v9(&tx)?;
            }
            other => return Err(MemoryError::UnsupportedSchema(other)),
        }
        let instance = tx.query_row(
            "SELECT instance_id FROM memory_store_meta WHERE id=1",
            [],
            |row| row.get(0),
        )?;
        let seq = i64::try_from(after_seq)
            .map_err(|_| MemoryError::Query("sequence out of range".into()))?;
        let limit = i64::try_from(limit).unwrap_or(i64::MAX);
        let mut batch = Vec::new();
        {
            let mut stmt = tx.prepare("SELECT seq,entry_id,op,at FROM memory_change_log WHERE seq>?1 ORDER BY seq LIMIT ?2")?;
            let mut rows = stmt.query(params![seq, limit])?;
            while let Some(row) = rows.next()? {
                let op: String = row.get(2)?;
                let op = match op.as_str() {
                    "upsert" => MemoryChangeOp::Upsert,
                    "delete" => MemoryChangeOp::Delete,
                    _ => return Err(MemoryError::Query("invalid change operation".into())),
                };
                let number: i64 = row.get(0)?;
                let entry_id = row.get(1)?;
                let change = MemoryChange {
                    seq: u64::try_from(number)
                        .map_err(|_| MemoryError::Query("invalid sequence".into()))?,
                    memory_id: id.clone(),
                    entry_id,
                    op,
                    at: row.get(3)?,
                };
                let entry = if op == MemoryChangeOp::Upsert {
                    let found: Option<(String, String)> = tx
                        .query_row(
                            "SELECT workflow_id,data FROM memory_entries WHERE id=?1",
                            [entry_id],
                            |row| Ok((row.get(0)?, row.get(1)?)),
                        )
                        .optional()?;
                    found
                        .map(|(workflow_id, canonical_data)| -> Result<_, MemoryError> {
                            Ok(MemoryEntryRecord {
                                entry_id,
                                workflow_id,
                                data: serde_json::from_str(&canonical_data)?,
                                canonical_data,
                            })
                        })
                        .transpose()?
                } else {
                    None
                };
                batch.push((change, entry));
            }
        }
        verify_child_identity(&path, stat.info.identity)?;
        if pinned
            .stat_at(&filename)
            .map_err(std::io::Error::other)?
            .info
            .identity
            != stat.info.identity
        {
            return Err(std::io::Error::other("memory database changed during replay").into());
        }
        pinned.require_identity().map_err(std::io::Error::other)?;
        tx.commit()?;
        Ok(Some((instance, batch)))
    }
    /// Database incarnation identifier, if the database exists.
    pub fn db_instance_id(&self, id: &MemoryId) -> Result<Option<String>, MemoryError> {
        let Some(conn) = self.open(id, false)? else {
            return Ok(None);
        };
        Ok(Some(conn.query_row(
            "SELECT instance_id FROM memory_store_meta WHERE id=1",
            [],
            |r| r.get(0),
        )?))
    }
    /// Ordered mutations after a sequence number.
    pub fn changes_since(
        &self,
        id: &MemoryId,
        seq: u64,
        limit: usize,
    ) -> Result<Vec<MemoryChange>, MemoryError> {
        if limit == 0 {
            return Ok(Vec::new());
        }
        let Some(conn) = self.open(id, false)? else {
            return Ok(Vec::new());
        };
        let seq =
            i64::try_from(seq).map_err(|_| MemoryError::Query("sequence out of range".into()))?;
        let limit = i64::try_from(limit).unwrap_or(i64::MAX);
        let mut stmt = conn.prepare(
            "SELECT seq,entry_id,op,at FROM memory_change_log WHERE seq>?1 ORDER BY seq LIMIT ?2",
        )?;
        let mut rows = stmt.query(params![seq, limit])?;
        let mut out = Vec::new();
        while let Some(row) = rows.next()? {
            let op: String = row.get(2)?;
            let op = match op.as_str() {
                "upsert" => MemoryChangeOp::Upsert,
                "delete" => MemoryChangeOp::Delete,
                _ => return Err(MemoryError::Query("invalid change operation".into())),
            };
            let number: i64 = row.get(0)?;
            out.push(MemoryChange {
                seq: u64::try_from(number)
                    .map_err(|_| MemoryError::Query("invalid sequence".into()))?,
                memory_id: id.clone(),
                entry_id: row.get(1)?,
                op,
                at: row.get(3)?,
            });
        }
        Ok(out)
    }
    /// Fetch a live entry without recording a reference.
    pub fn get_entry(
        &self,
        id: &MemoryId,
        entry_id: EntryId,
    ) -> Result<Option<MemoryEntryRecord>, MemoryError> {
        let Some(conn) = self.open(id, false)? else {
            return Ok(None);
        };
        let row: Option<(String, String)> = conn
            .query_row(
                "SELECT workflow_id,data FROM memory_entries WHERE id=?1",
                [entry_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        row.map(|(workflow_id, canonical_data)| {
            Ok(MemoryEntryRecord {
                entry_id,
                workflow_id,
                data: serde_json::from_str(&canonical_data)?,
                canonical_data,
            })
        })
        .transpose()
    }
    /// Recheck live candidate contents and record references atomically.
    pub fn load_entries_and_record_references(
        &self,
        id: &MemoryId,
        entry_ids: &[EntryId],
        workflow_id: Option<&str>,
        required_substring: &str,
    ) -> Result<Vec<MemoryEntry>, MemoryError> {
        if entry_ids.is_empty() {
            return Ok(Vec::new());
        }
        let Some(mut conn) = self.open(id, false)? else {
            return Ok(Vec::new());
        };
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut ids = entry_ids.to_vec();
        ids.sort_unstable();
        ids.dedup();
        let now = self.clock.now().to_rfc3339();
        let mut result = Vec::new();
        for entry_id in ids {
            let row: Option<(String, String)> = tx
                .query_row(
                    "SELECT workflow_id,data FROM memory_entries WHERE id=?1",
                    [entry_id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            if let Some((workflow, data)) = row {
                if workflow_id.is_some_and(|w| w != workflow) || !data.contains(required_substring)
                {
                    continue;
                }
                let value = serde_json::from_str(&data)?;
                tx.execute(
                    "INSERT INTO memory_entry_references(entry_id,referenced_at) VALUES(?1,?2)",
                    params![entry_id, now],
                )?;
                result.push(MemoryEntry {
                    workflow_id: workflow,
                    data: value,
                });
            }
        }
        tx.commit()?;
        Ok(result)
    }
}
