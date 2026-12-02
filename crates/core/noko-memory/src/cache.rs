//! Owner-rooted disposable retrieval cache.
//!
//! The host supplies an owner-specific root; operation payloads must never choose it.
#[cfg(not(unix))]
use rusqlite::{Connection, OpenFlags, TransactionBehavior};
use rusqlite::{Transaction, params};

use std::time::Duration;

mod admission;
mod authority;
#[cfg(unix)]
mod bound_vfs;
mod canonical;
mod exchange;
pub use authority::BindingStore;
use canonical::{nfc, swift_json};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

/// Largest accepted input or output frame in bytes.
pub const MAXIMUM_FRAME_BYTES: i64 = 67_108_864;
const APPLICATION_ID: i64 = 1_380_533_064;
// Exchange revisions reserve this prefix; ordinary content hashes are mapped out
// of it so an exchange revision cannot be recreated by a later regular put.
const EXCHANGE_REVISION_PREFIX: &str = "00000000000000000000000000000000";

/// Cache operation failure.
#[derive(Debug, thiserror::Error)]
pub enum CacheError {
    #[error("invalid cache input: {0}")]
    Invalid(&'static str),
    #[error("foreign or unsupported cache database")]
    ForeignDatabase,
    #[error("cache capacity cannot accommodate protected entries")]
    ProtectedCapacity,
    #[error("cache revision conflict: {0}")]
    RevisionConflict(String),
    #[error("cache is busy")]
    Busy,
    #[error("cache frame exceeds its budget")]
    Oversized,
    #[error("database error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),
}

/// Fixed retrieval lifetime and global per-cache capacity.
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CachePolicy {
    pub ttl_seconds: i64,
    pub max_bytes: i64,
}
impl Default for CachePolicy {
    fn default() -> Self {
        Self {
            ttl_seconds: 86_400,
            max_bytes: 268_435_456,
        }
    }
}
impl CachePolicy {
    fn validate(self) -> Result<(), CacheError> {
        if !(1..=31_536_000).contains(&self.ttl_seconds)
            || !(1..=68_719_476_736).contains(&self.max_bytes)
        {
            return Err(CacheError::Invalid("policy bounds"));
        }
        Ok(())
    }
}

/// Snapshot of cache usage after an operation.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CacheStats {
    pub entry_count: i64,
    pub byte_count: i64,
    pub expired_count: usize,
    pub evicted_count: usize,
    pub protected_byte_count: i64,
    pub policy: CachePolicy,
}

/// Cache handle bound to an owner-specific directory chosen by the trusted host.
#[derive(Clone, Debug)]
pub struct CacheStore {
    root: PathBuf,
}
impl CacheStore {
    /// Bind the store to a host-selected, owner-specific root directory.
    pub fn new(owner_root: impl AsRef<Path>) -> Self {
        Self {
            root: owner_root.as_ref().to_owned(),
        }
    }
    #[cfg(not(unix))]
    fn path(&self, id: &str) -> Result<PathBuf, CacheError> {
        self.path_for(id, false)
    }
    fn path_for(&self, id: &str, maintenance: bool) -> Result<PathBuf, CacheError> {
        let valid = !id.is_empty()
            && id.len() <= 128
            && id.as_bytes()[0].is_ascii_alphanumeric()
            && id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'));
        if !valid || (!maintenance && (id.starts_with("x-gateway-") || id.starts_with("x-plugin-")))
        {
            return Err(CacheError::Invalid("cache id"));
        }
        Ok(std::fs::canonicalize(&self.root)
            .unwrap_or_else(|_| self.root.clone())
            .join(format!("{id}.cache.sqlite")))
    }
    fn transaction<T>(
        &self,
        id: &str,
        operation: impl FnOnce(&Transaction<'_>) -> Result<T, CacheError>,
    ) -> Result<T, CacheError> {
        self.transaction_inner(id, false, None, operation)
    }
    fn transaction_inner<T>(
        &self,
        id: &str,
        existing_only: bool,
        expected: Option<(u64, u64)>,
        operation: impl FnOnce(&Transaction<'_>) -> Result<T, CacheError>,
    ) -> Result<T, CacheError> {
        #[cfg(unix)]
        {
            if !existing_only {
                use std::os::unix::fs::DirBuilderExt;
                std::fs::DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(&self.root)?;
            }
            let path = self.path_for(id, existing_only)?;
            admission::execute(&self.root, &path, expected, existing_only, None, operation)
        }
        #[cfg(not(unix))]
        {
            let path = self.path_for(id, existing_only)?;
            if existing_only || std::fs::symlink_metadata(&path).is_ok() {
                return admission::execute(
                    &self.root,
                    &path,
                    expected,
                    existing_only,
                    None,
                    operation,
                );
            }
            if !existing_only {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
                    std::fs::DirBuilder::new()
                        .recursive(true)
                        .mode(0o700)
                        .create(&self.root)?;
                    let path = self.path(id)?;
                    match std::fs::OpenOptions::new()
                        .write(true)
                        .create_new(true)
                        .mode(0o600)
                        .open(&path)
                    {
                        Ok(_) => {}
                        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                            return admission::execute(
                                &self.root,
                                &path,
                                expected,
                                existing_only,
                                None,
                                operation,
                            );
                        }
                        Err(e) => return Err(e.into()),
                    }
                }
                #[cfg(not(unix))]
                std::fs::create_dir_all(&self.root)?;
            }
            let path = self.path(id)?;
            #[cfg(unix)]
            let file = {
                use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
                let file = std::fs::OpenOptions::new()
                    .read(true)
                    .custom_flags(rustix::fs::OFlags::NOFOLLOW.bits() as i32)
                    .open(&path)?;
                let metadata = file.metadata()?;
                if !metadata.is_file() || metadata.nlink() != 1 {
                    return Err(CacheError::ForeignDatabase);
                }
                file
            };
            let mut flags = OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW;
            if !existing_only {
                flags |= OpenFlags::SQLITE_OPEN_CREATE;
            }
            let mut db = Connection::open_with_flags(&path, flags)?;
            db.busy_timeout(Duration::from_secs(5))?;
            db.create_scalar_function(
                "cache_nfc",
                1,
                rusqlite::functions::FunctionFlags::SQLITE_DETERMINISTIC,
                |ctx| Ok(nfc(ctx.get::<String>(0)?.as_str())),
            )?;
            let app: i64 = db.pragma_query_value(None, "application_id", |r| r.get(0))?;
            let version: i64 = db.pragma_query_value(None, "user_version", |r| r.get(0))?;
            let tables: i64 = db.query_row(
                "SELECT count(*) FROM sqlite_master WHERE type='table'",
                [],
                |r| r.get(0),
            )?;
            if !(app == APPLICATION_ID || (!existing_only && app == 0 && tables == 0))
                || !(0..=2).contains(&version)
            {
                return Err(CacheError::ForeignDatabase);
            }
            #[cfg(unix)]
            {
                use std::os::unix::fs::{MetadataExt, PermissionsExt};
                let held = file.metadata()?;
                let current = std::fs::symlink_metadata(&path)?;
                if !current.is_file()
                    || held.dev() != current.dev()
                    || held.ino() != current.ino()
                    || held.nlink() != 1
                {
                    return Err(CacheError::ForeignDatabase);
                }
                file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
            }
            db.pragma_update(None, "auto_vacuum", "FULL")?;
            db.pragma_update(None, "journal_mode", "DELETE")?;
            db.pragma_update(None, "secure_delete", "ON")?;
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let locked_app: i64 = tx.pragma_query_value(None, "application_id", |r| r.get(0))?;
            let locked_version: i64 = tx.pragma_query_value(None, "user_version", |r| r.get(0))?;
            let locked_tables: i64 = tx.query_row(
                "SELECT count(*) FROM sqlite_master WHERE type='table'",
                [],
                |r| r.get(0),
            )?;
            if !(locked_app == APPLICATION_ID
                || (!existing_only && locked_app == 0 && locked_tables == 0))
                || !(0..=2).contains(&locked_version)
            {
                return Err(CacheError::ForeignDatabase);
            }
            tx.execute_batch("PRAGMA application_id=1380533064; PRAGMA user_version=2; CREATE TABLE IF NOT EXISTS cache_policy(id INTEGER PRIMARY KEY CHECK(id=1), ttl_seconds INTEGER NOT NULL, max_bytes INTEGER NOT NULL, sequence INTEGER NOT NULL); INSERT OR IGNORE INTO cache_policy VALUES(1,86400,268435456,0); CREATE TABLE IF NOT EXISTS cache_entries(scope TEXT NOT NULL,key TEXT NOT NULL,payload_json TEXT NOT NULL,fetched_ms INTEGER NOT NULL,revision TEXT NOT NULL,byte_count INTEGER NOT NULL,access_seq INTEGER NOT NULL,protected INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(scope,key));")?;
            let has_protected = {
                let mut stmt = tx.prepare("PRAGMA table_info(cache_entries)")?;
                let cols = stmt
                    .query_map([], |r| r.get::<_, String>(1))?
                    .collect::<Result<Vec<_>, _>>()?;
                cols.iter().any(|c| c == "protected")
            };
            if !has_protected {
                tx.execute_batch(
                    "ALTER TABLE cache_entries ADD COLUMN protected INTEGER NOT NULL DEFAULT 0",
                )?;
            }
            tx.execute_batch("CREATE INDEX IF NOT EXISTS cache_lru ON cache_entries(access_seq,scope,key); CREATE INDEX IF NOT EXISTS cache_expiry ON cache_entries(fetched_ms);")?;
            let ambiguous: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM cache_entries GROUP BY cache_nfc(scope),cache_nfc(key) HAVING count(*) > 1)",
            [], |row| row.get(0),
        )?;
            if ambiguous {
                return Err(CacheError::Invalid("ambiguous canonical cache keys"));
            }
            let result = operation(&tx)?;
            tx.commit()?;
            Ok(result)
        }
    }
    /// Change policy atomically, expiring under both old and new policies.
    pub fn configure(
        &self,
        id: &str,
        policy: CachePolicy,
        now_ms: i64,
    ) -> Result<CacheStats, CacheError> {
        policy.validate()?;
        self.transaction(id, |tx| {
            let old = read_policy(tx)?;
            let mut expired = expire(tx, old, now_ms)?;
            tx.execute(
                "UPDATE cache_policy SET ttl_seconds=?1,max_bytes=?2 WHERE id=1",
                params![policy.ttl_seconds, policy.max_bytes],
            )?;
            expired += expire(tx, policy, now_ms)?;
            let evicted = evict(tx, policy)?;
            stats(tx, policy, expired, evicted)
        })
    }
    /// Expire and evict disposable entries according to the current policy.
    pub fn prune(&self, id: &str, now_ms: i64) -> Result<CacheStats, CacheError> {
        self.transaction(id, |tx| {
            let policy = read_policy(tx)?;
            let expired = expire(tx, policy, now_ms)?;
            let evicted = evict(tx, policy)?;
            stats(tx, policy, expired, evicted)
        })
    }
}
fn read_policy(tx: &Transaction<'_>) -> Result<CachePolicy, CacheError> {
    Ok(tx.query_row(
        "SELECT ttl_seconds,max_bytes FROM cache_policy WHERE id=1",
        [],
        |r| {
            Ok(CachePolicy {
                ttl_seconds: r.get(0)?,
                max_bytes: r.get(1)?,
            })
        },
    )?)
}
fn expire(tx: &Transaction<'_>, policy: CachePolicy, now_ms: i64) -> Result<usize, CacheError> {
    Ok(tx.execute(
        "DELETE FROM cache_entries WHERE fetched_ms<=?1",
        [now_ms.saturating_sub(policy.ttl_seconds * 1000)],
    )?)
}
fn evict(tx: &Transaction<'_>, policy: CachePolicy) -> Result<usize, CacheError> {
    let mut count = 0;
    loop {
        let bytes: i64 = tx.query_row(
            "SELECT coalesce(sum(byte_count),0) FROM cache_entries",
            [],
            |r| r.get(0),
        )?;
        if bytes <= policy.max_bytes {
            return Ok(count);
        }
        let removed = tx.execute("DELETE FROM cache_entries WHERE (scope,key)=(SELECT scope,key FROM cache_entries WHERE protected=0 ORDER BY access_seq,scope,key LIMIT 1)", [])?;
        if removed == 0 {
            return Err(CacheError::ProtectedCapacity);
        }
        count += removed;
    }
}
fn stats(
    tx: &Transaction<'_>,
    policy: CachePolicy,
    expired_count: usize,
    evicted_count: usize,
) -> Result<CacheStats, CacheError> {
    let (entry_count, byte_count, protected_byte_count) = tx.query_row("SELECT count(*),coalesce(sum(byte_count),0),coalesce(sum(CASE WHEN protected=1 THEN byte_count ELSE 0 END),0) FROM cache_entries", [], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?)))?;
    Ok(CacheStats {
        entry_count,
        byte_count,
        expired_count,
        evicted_count,
        protected_byte_count,
        policy,
    })
}

/// One value to insert. Times use milliseconds since the Unix epoch.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CachePut {
    pub key: String,
    pub fetched_at: String,
    pub payload: serde_json::Value,
    #[serde(default)]
    pub protect_from_eviction: bool,
}
/// A revision-checked cache key.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct CacheReference {
    pub key: String,
    pub revision: String,
}
/// A revision-checked protection update.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CacheProtection {
    pub key: String,
    pub revision: String,
    pub protect_from_eviction: bool,
}
/// Cache entry metadata and optionally its payload.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CacheEntry {
    pub key: String,
    pub scope: String,
    pub revision: String,
    pub fetched_at: String,
    pub expires_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub payload: Option<serde_json::Value>,
    pub byte_count: i64,
    pub protect_from_eviction: bool,
}
/// Per-key operation outcome.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CacheLookup {
    pub key: String,
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub entry: Option<CacheEntry>,
}
/// Atomic operation result.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CacheResult {
    pub results: Vec<CacheLookup>,
    pub deleted_count: usize,
    pub stats: CacheStats,
}
fn valid_name(s: &str, max: usize) -> bool {
    !s.is_empty()
        && s.len() <= max
        && s.trim_matches(|c: char| c.is_whitespace() || c == '\u{200b}') == s
        && !s.contains('\0')
}
fn validate<'a>(
    scope: &str,
    keys: impl IntoIterator<Item = &'a str>,
    empty: bool,
) -> Result<(), CacheError> {
    if !valid_name(scope, 512) {
        return Err(CacheError::Invalid("scope"));
    }
    let mut seen = std::collections::HashSet::new();
    for key in keys {
        if !valid_name(key, 1024) || !seen.insert(nfc(key)) || seen.len() > 1024 {
            return Err(CacheError::Invalid("keys"));
        }
    }
    if !empty && seen.is_empty() {
        return Err(CacheError::Invalid("empty batch"));
    }
    Ok(())
}
fn valid_revision(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
fn timestamp(ms: i64) -> Result<String, CacheError> {
    use chrono::SecondsFormat;
    Ok(chrono::DateTime::from_timestamp_millis(ms)
        .ok_or(CacheError::Invalid("timestamp"))?
        .to_rfc3339_opts(SecondsFormat::Millis, true))
}
fn next_sequence(tx: &Transaction<'_>) -> Result<i64, CacheError> {
    let n: i64 = tx.query_row("SELECT sequence FROM cache_policy WHERE id=1", [], |r| {
        r.get(0)
    })?;
    let n = n
        .checked_add(1)
        .ok_or(CacheError::Invalid("sequence exhausted"))?;
    tx.execute("UPDATE cache_policy SET sequence=?1 WHERE id=1", [n])?;
    Ok(n)
}
fn lookup(key: &str, status: &str, reason: Option<&str>, entry: Option<CacheEntry>) -> CacheLookup {
    CacheLookup {
        key: key.to_owned(),
        status: status.to_owned(),
        reason: reason.map(str::to_owned),
        entry,
    }
}
fn read_entry(
    tx: &Transaction<'_>,
    scope: &str,
    key: &str,
    policy: CachePolicy,
    with_payload: bool,
) -> Result<Option<CacheEntry>, CacheError> {
    use rusqlite::OptionalExtension;
    let row: Option<(Option<String>, i64, String, i64, bool)> = tx.query_row("SELECT CASE WHEN ?3 THEN payload_json END,fetched_ms,revision,byte_count,protected FROM cache_entries WHERE cache_nfc(scope)=cache_nfc(?1) AND cache_nfc(key)=cache_nfc(?2)", params![scope,key,with_payload], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?))).optional()?;
    row.map(|(payload, fetched, revision, bytes, protected)| {
        Ok(CacheEntry {
            key: key.to_owned(),
            scope: scope.to_owned(),
            revision,
            fetched_at: timestamp(fetched)?,
            expires_at: timestamp(
                fetched
                    .checked_add(policy.ttl_seconds * 1000)
                    .ok_or(CacheError::Invalid("timestamp"))?,
            )?,
            payload: if with_payload {
                Some(serde_json::from_str(
                    &payload.ok_or(CacheError::Invalid("missing payload"))?,
                )?)
            } else {
                None
            },
            byte_count: bytes,
            protect_from_eviction: protected,
        })
    })
    .transpose()
}
impl CacheStore {
    /// Insert a batch atomically; a stale input fails the entire transaction.
    pub fn put(
        &self,
        id: &str,
        scope: &str,
        entries: &[CachePut],
        now_ms: i64,
    ) -> Result<CacheResult, CacheError> {
        self.put_with_options(id, scope, entries, now_ms, None, false)
    }
    /// Insert a batch with optional committed references and stale-write skipping.
    pub fn put_with_options(
        &self,
        id: &str,
        scope: &str,
        entries: &[CachePut],
        now_ms: i64,
        references: Option<&serde_json::Value>,
        skip_newer: bool,
    ) -> Result<CacheResult, CacheError> {
        use rusqlite::OptionalExtension;
        validate(scope, entries.iter().map(|e| e.key.as_str()), false)?;
        let retained = references
            .map(|r| collect_references(r, scope))
            .transpose()?;
        self.transaction(id, |tx| {
            let policy = read_policy(tx)?;
            let mut skipped = Vec::new();
            let mut prepared = Vec::new();
            let mut total = 0_i64;
            for entry in entries {
                let fetched = chrono::DateTime::parse_from_rfc3339(&entry.fetched_at).map_err(|_| CacheError::Invalid("fetchedAt"))?.timestamp_millis();
                if fetched < 0 || fetched > now_ms || fetched.saturating_add(policy.ttl_seconds * 1000) <= now_ms { return Err(CacheError::Invalid("fetchedAt")); }
                let previous: Option<i64> = tx.query_row("SELECT fetched_ms FROM cache_entries WHERE cache_nfc(scope)=cache_nfc(?1) AND cache_nfc(key)=cache_nfc(?2)", params![scope,entry.key], |r| r.get(0)).optional()?;
                if previous.is_some_and(|p| p > fetched) {
                    if skip_newer { skipped.push(lookup(&entry.key,"skipped",Some("newerEntry"),None)); continue; }
                    return Err(CacheError::Invalid("newer entry exists"));
                }
                let payload = swift_json(&entry.payload)?;
                let bytes = i64::try_from(payload.len() + entry.key.len() + scope.len() + 512).map_err(|_| CacheError::Oversized)?;
                total = total.checked_add(bytes).ok_or(CacheError::Oversized)?;
                if total > policy.max_bytes.min(MAXIMUM_FRAME_BYTES) { return Err(CacheError::Oversized); }
                let canonical = serde_json::json!({"key": entry.key, "fetchedAt": timestamp(fetched)?, "payload": entry.payload});
                let mut digest = ring::digest::Context::new(&ring::digest::SHA256);
                digest.update(scope.as_bytes()); digest.update(&[0]); digest.update(swift_json(&canonical)?.as_bytes());
                let mut revision = digest.finish().as_ref().iter().map(|b| format!("{b:02x}")).collect::<String>();
                if revision.starts_with(EXCHANGE_REVISION_PREFIX) { revision.replace_range(..1, "1"); }
                prepared.push((entry, fetched, payload, bytes, revision));
            }
            let expired = expire(tx, policy, now_ms)?;
            if let Some(retained) = &retained { reconcile_rows(tx, scope, retained, policy)?; }
            let mut results = skipped;
            for (entry, fetched, payload, bytes, revision) in prepared {
                let seq = next_sequence(tx)?;
                let existing: Option<(String, String)> = tx.query_row(
                    "SELECT scope,key FROM cache_entries WHERE cache_nfc(scope)=cache_nfc(?1) AND cache_nfc(key)=cache_nfc(?2)",
                    params![scope, entry.key], |row| Ok((row.get(0)?, row.get(1)?)),
                ).optional()?;
                let (stored_scope, stored_key) = existing.unwrap_or_else(|| (scope.to_owned(), entry.key.clone()));
                tx.execute("INSERT INTO cache_entries(scope,key,payload_json,fetched_ms,revision,byte_count,access_seq,protected) VALUES(?1,?2,?3,?4,?5,?6,?7,?8) ON CONFLICT(scope,key) DO UPDATE SET payload_json=excluded.payload_json,fetched_ms=excluded.fetched_ms,revision=excluded.revision,byte_count=excluded.byte_count,access_seq=excluded.access_seq,protected=max(cache_entries.protected,excluded.protected)", params![stored_scope,stored_key,payload,fetched,revision,bytes,seq,entry.protect_from_eviction])?;
                results.push(lookup(&entry.key,"stored",None,read_entry(tx,scope,&entry.key,policy,false)?));
            }
            let protected: i64 = tx.query_row("SELECT coalesce(sum(byte_count),0) FROM cache_entries WHERE protected=1", [], |r| r.get(0))?;
            let protected_batch = results.iter().filter_map(|r| r.entry.as_ref()).filter(|e| e.protect_from_eviction).map(|e| e.byte_count).sum::<i64>();
            if protected - protected_batch + total > policy.max_bytes { return Err(CacheError::ProtectedCapacity); }
            let evicted = evict(tx,policy)?;
            Ok(CacheResult { results, deleted_count: 0, stats: stats(tx,policy,expired,evicted)? })
        })
    }
    /// Enumerate keys in a scope without changing access order.
    pub fn keys(&self, id: &str, scope: &str, limit: usize) -> Result<Vec<String>, CacheError> {
        validate(scope, std::iter::empty::<&str>(), true)?;
        if limit == 0 || limit > 1000 {
            return Err(CacheError::Invalid("key limit"));
        }
        self.transaction_inner(id, true, None, |tx| {
            let mut statement = tx.prepare("SELECT key FROM cache_entries WHERE cache_nfc(scope)=cache_nfc(?1) ORDER BY key LIMIT ?2")?;
            let keys = statement.query_map(params![scope, limit as i64], |row| row.get(0))?.collect::<Result<Vec<String>, _>>()?;
            Ok(keys)
        })
    }
    /// Read a batch and optionally update its LRU order; TTL is never extended.
    pub fn get(
        &self,
        id: &str,
        scope: &str,
        keys: &[String],
        now_ms: i64,
        max_bytes: i64,
        touch: bool,
    ) -> Result<CacheResult, CacheError> {
        validate(scope, keys.iter().map(String::as_str), true)?;
        if !(1..=MAXIMUM_FRAME_BYTES).contains(&max_bytes) {
            return Err(CacheError::Invalid("output budget"));
        }
        self.transaction(id, |tx| {
            let policy = read_policy(tx)?;
            let mut results = Vec::new();
            let mut bytes = 0_i64;
            for key in keys {
                match read_entry(tx, scope, key, policy, false)? {
                    None => results.push(lookup(key, "miss", Some("notFound"), None)),
                    Some(entry) => {
                        let fetched = chrono::DateTime::parse_from_rfc3339(&entry.fetched_at)
                            .map_err(|_| CacheError::Invalid("timestamp"))?
                            .timestamp_millis();
                        if fetched.saturating_add(policy.ttl_seconds * 1000) <= now_ms {
                            results.push(lookup(key, "miss", Some("expired"), None));
                            continue;
                        }
                        let payload_bytes: i64 = tx.query_row(
                            "SELECT length(CAST(payload_json AS BLOB)) FROM cache_entries WHERE cache_nfc(scope)=cache_nfc(?1) AND cache_nfc(key)=cache_nfc(?2)",
                            params![scope, key],
                            |row| row.get(0),
                        )?;
                        bytes = bytes
                            .checked_add(entry.byte_count.max(payload_bytes))
                            .ok_or(CacheError::Oversized)?;
                        if bytes > max_bytes {
                            return Err(CacheError::Oversized);
                        }
                        let entry = read_entry(tx, scope, key, policy, true)?
                            .ok_or(CacheError::Invalid("missing entry"))?;
                        if touch {
                            let seq = next_sequence(tx)?;
                            tx.execute(
                                "UPDATE cache_entries SET access_seq=?1 WHERE cache_nfc(scope)=cache_nfc(?2) AND cache_nfc(key)=cache_nfc(?3)",
                                params![seq, scope, key],
                            )?;
                        }
                        results.push(lookup(key, "hit", None, Some(entry)));
                    }
                }
            }
            let expired = expire(tx, policy, now_ms)?;
            let result = CacheResult {
                results,
                deleted_count: 0,
                stats: stats(tx, policy, expired, 0)?,
            };
            if i64::try_from(serde_json::to_vec(&result)?.len())
                .map_err(|_| CacheError::Oversized)?
                > max_bytes
            {
                return Err(CacheError::Oversized);
            }
            Ok(result)
        })
    }
    /// Delete existing keys only if every live revision matches.
    pub fn delete(
        &self,
        id: &str,
        scope: &str,
        entries: &[CacheReference],
        now_ms: i64,
    ) -> Result<CacheResult, CacheError> {
        validate(scope, entries.iter().map(|e| e.key.as_str()), false)?;
        if entries.iter().any(|e| !valid_revision(&e.revision)) {
            return Err(CacheError::Invalid("revision"));
        }
        self.transaction(id, |tx| {
            let policy = read_policy(tx)?;
            let expired = expire(tx, policy, now_ms)?;
            let mut deleted = 0;
            for entry in entries {
                if let Some(current) = read_entry(tx, scope, &entry.key, policy, false)? {
                    if current.revision != entry.revision {
                        return Err(CacheError::RevisionConflict(entry.key.clone()));
                    }
                    deleted += tx.execute(
                        "DELETE FROM cache_entries WHERE cache_nfc(scope)=cache_nfc(?1) AND cache_nfc(key)=cache_nfc(?2)",
                        params![scope, entry.key],
                    )?;
                }
            }
            Ok(CacheResult {
                results: vec![],
                deleted_count: deleted,
                stats: stats(tx, policy, expired, 0)?,
            })
        })
    }
    /// Set capacity protection only if every live revision matches.
    pub fn protect(
        &self,
        id: &str,
        scope: &str,
        entries: &[CacheProtection],
        now_ms: i64,
    ) -> Result<CacheResult, CacheError> {
        validate(scope, entries.iter().map(|e| e.key.as_str()), false)?;
        if entries.iter().any(|e| !valid_revision(&e.revision)) {
            return Err(CacheError::Invalid("revision"));
        }
        self.transaction(id, |tx| {
            let policy = read_policy(tx)?;
            let expired = expire(tx, policy, now_ms)?;
            let mut results = Vec::new();
            for entry in entries {
                let current = read_entry(tx, scope, &entry.key, policy, false)?
                    .ok_or_else(|| CacheError::RevisionConflict(entry.key.clone()))?;
                if current.revision != entry.revision {
                    return Err(CacheError::RevisionConflict(entry.key.clone()));
                }
                tx.execute(
                    "UPDATE cache_entries SET protected=?1 WHERE cache_nfc(scope)=cache_nfc(?2) AND cache_nfc(key)=cache_nfc(?3)",
                    params![entry.protect_from_eviction, scope, entry.key],
                )?;
                results.push(lookup(
                    &entry.key,
                    if entry.protect_from_eviction {
                        "protected"
                    } else {
                        "released"
                    },
                    None,
                    read_entry(tx, scope, &entry.key, policy, false)?,
                ));
            }
            Ok(CacheResult {
                results,
                deleted_count: 0,
                stats: stats(tx, policy, expired, 0)?,
            })
        })
    }
}

fn collect_references(
    snapshot: &serde_json::Value,
    scope: &str,
) -> Result<std::collections::BTreeMap<String, String>, CacheError> {
    if !snapshot.is_object() && !snapshot.is_array() {
        return Err(CacheError::Invalid("reference snapshot"));
    }
    let mut found = std::collections::BTreeMap::new();
    let mut stack = vec![(snapshot, 0_usize)];
    let mut nodes = 0_usize;
    while let Some((value, depth)) = stack.pop() {
        nodes += 1;
        if depth > 64 || nodes > 1_000_000 {
            return Err(CacheError::Invalid("reference snapshot bounds"));
        }
        match value {
            serde_json::Value::Object(map)
                if map.contains_key("key") && map.contains_key("revision") =>
            {
                if map
                    .get("scope")
                    .and_then(serde_json::Value::as_str)
                    .is_some_and(|s| nfc(s) != nfc(scope))
                {
                    continue;
                }
                let key = map["key"]
                    .as_str()
                    .ok_or(CacheError::Invalid("reference key"))?;
                let revision = map["revision"]
                    .as_str()
                    .ok_or(CacheError::Invalid("reference revision"))?;
                if !valid_name(key, 1024) || !valid_revision(revision) {
                    return Err(CacheError::Invalid("reference"));
                }
                if let Some(old) = found.insert(nfc(key), revision.to_owned())
                    && old != revision
                {
                    return Err(CacheError::RevisionConflict(key.to_owned()));
                }
                if found.len() > 10_000 {
                    return Err(CacheError::Invalid("reference count"));
                }
            }
            serde_json::Value::Object(map) => stack.extend(map.values().map(|v| (v, depth + 1))),
            serde_json::Value::Array(items) => stack.extend(items.iter().map(|v| (v, depth + 1))),
            _ => {}
        }
    }
    Ok(found)
}
impl CacheStore {
    /// Reconcile one scope's protection against a committed reference snapshot.
    pub fn reconcile(
        &self,
        id: &str,
        scope: &str,
        snapshot: &serde_json::Value,
        now_ms: i64,
    ) -> Result<CacheResult, CacheError> {
        validate(scope, std::iter::empty(), true)?;
        let retained = collect_references(snapshot, scope)?;
        self.transaction(id, |tx| {
            let policy = read_policy(tx)?;
            let expired = expire(tx, policy, now_ms)?;
            let results = reconcile_rows(tx, scope, &retained, policy)?;
            Ok(CacheResult {
                results,
                deleted_count: 0,
                stats: stats(tx, policy, expired, 0)?,
            })
        })
    }
}

fn reconcile_rows(
    tx: &Transaction<'_>,
    scope: &str,
    retained: &std::collections::BTreeMap<String, String>,
    policy: CachePolicy,
) -> Result<Vec<CacheLookup>, CacheError> {
    for (key, revision) in retained {
        if let Some(current) = read_entry(tx, scope, key, policy, false)?
            && current.revision != *revision
        {
            return Err(CacheError::RevisionConflict(key.clone()));
        }
    }
    let mut stmt = tx.prepare(
        "SELECT key,protected FROM cache_entries WHERE cache_nfc(scope)=cache_nfc(?1) ORDER BY key",
    )?;
    let rows = stmt
        .query_map([scope], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    let mut results = Vec::new();
    for (key, protected) in rows {
        let desired = retained.contains_key(&nfc(&key));
        if desired != protected {
            tx.execute(
                "UPDATE cache_entries SET protected=?1 WHERE cache_nfc(scope)=cache_nfc(?2) AND cache_nfc(key)=cache_nfc(?3)",
                params![desired, scope, key],
            )?;
            results.push(lookup(
                &key,
                if desired { "protected" } else { "released" },
                None,
                None,
            ));
        }
    }
    for key in retained.keys() {
        if read_entry(tx, scope, key, policy, false)?.is_none() {
            results.push(lookup(key, "missing", Some("notFound"), None));
        }
    }
    Ok(results)
}

/// Outcome of bounded maintenance over explicitly selected caches.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CacheMaintenanceResult {
    pub status: String,
    pub cache_count: usize,
    pub failed_cache_count: usize,
    pub failed_cache_ids: Vec<String>,
    pub deferred_cache_count: usize,
    pub skipped_cache_count: usize,
    pub entry_count: i64,
    pub byte_count: i64,
    pub protected_byte_count: i64,
    pub expired_entry_count: usize,
    pub evicted_entry_count: usize,
}
impl CacheStore {
    /// Maintain only existing named owner stores within a monotonic time budget.
    pub fn maintain(
        &self,
        ids: &[String],
        now_ms: i64,
        duration: Duration,
    ) -> Result<CacheMaintenanceResult, CacheError> {
        let start = std::time::Instant::now();
        self.maintain_with_clock(ids, now_ms, duration, || start.elapsed())
    }

    /// Maintain caches using a caller-supplied monotonic clock for deadline checks.
    pub fn maintain_with_clock(
        &self,
        ids: &[String],
        now_ms: i64,
        duration: Duration,
        mut clock: impl FnMut() -> Duration,
    ) -> Result<CacheMaintenanceResult, CacheError> {
        if ids.is_empty()
            || ids.len() > 1024
            || duration.is_zero()
            || duration > Duration::from_secs(3600)
        {
            return Err(CacheError::Invalid("maintenance bounds"));
        }
        let mut sorted = ids.to_vec();
        sorted.sort();
        sorted.dedup();
        if sorted.len() != ids.len() {
            return Err(CacheError::Invalid("duplicate cache id"));
        }
        for id in &sorted {
            self.path_for(id, true)?;
        }
        let started = clock();
        let mut result = CacheMaintenanceResult::default();
        for id in sorted {
            let path = self.path_for(&id, true)?;
            let metadata = match std::fs::symlink_metadata(path) {
                Ok(m) if m.file_type().is_file() => m,
                _ => {
                    result.skipped_cache_count += 1;
                    continue;
                }
            };
            #[cfg(unix)]
            {
                use std::os::unix::fs::MetadataExt;
                if metadata.nlink() != 1 {
                    result.skipped_cache_count += 1;
                    continue;
                }
            }
            #[cfg(not(unix))]
            let _ = metadata;
            if clock().saturating_sub(started) >= duration {
                result.deferred_cache_count += 1;
                continue;
            }
            #[cfg(unix)]
            let expected = {
                use std::os::unix::fs::MetadataExt;
                Some((metadata.dev(), metadata.ino()))
            };
            #[cfg(not(unix))]
            let expected = None;
            let outcome = self.transaction_inner(&id, true, expected, |tx| {
                let p = read_policy(tx)?;
                let expired = expire(tx, p, now_ms)?;
                let evicted = evict(tx, p)?;
                stats(tx, p, expired, evicted)
            });
            match outcome {
                Ok(s) => {
                    result.cache_count += 1;
                    result.entry_count += s.entry_count;
                    result.byte_count += s.byte_count;
                    result.protected_byte_count += s.protected_byte_count;
                    result.expired_entry_count += s.expired_count;
                    result.evicted_entry_count += s.evicted_count;
                }
                Err(CacheError::ForeignDatabase) => result.skipped_cache_count += 1,
                Err(CacheError::Busy) => result.deferred_cache_count += 1,
                Err(CacheError::Sqlite(rusqlite::Error::SqliteFailure(ref e, _)))
                    if matches!(
                        e.code,
                        rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked
                    ) =>
                {
                    result.deferred_cache_count += 1
                }
                Err(_) => {
                    result.failed_cache_count += 1;
                    if result.failed_cache_ids.len() < 32 {
                        result.failed_cache_ids.push(id);
                    }
                }
            }
        }
        result.status = if result.failed_cache_count > 0 {
            "failed"
        } else if result.deferred_cache_count > 0 {
            "deferred"
        } else {
            "ok"
        }
        .to_owned();
        Ok(result)
    }
}
