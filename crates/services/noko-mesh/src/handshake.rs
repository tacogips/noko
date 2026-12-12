//! Durable node epochs and peer handshake fencing.
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use crate::{
    ids::TailcatPeerId,
    ingress::{ConnPhase, PeerBinding},
    rpc::{HelloParams, HelloResult, NodeRole},
};
use noko_flock::{LockFile, LockMode};
use rusqlite::{Connection, OptionalExtension, params};

pub(crate) const MIGRATION_SQL: &str = "
CREATE TABLE IF NOT EXISTS self_node (singleton INTEGER PRIMARY KEY CHECK(singleton=1), epoch INTEGER NOT NULL, bot_id TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS peers (env_id TEXT PRIMARY KEY, peer_id TEXT NOT NULL UNIQUE, role TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS peer_bindings (env_id TEXT PRIMARY KEY REFERENCES peers(env_id) ON DELETE CASCADE, active_bot TEXT, known_epoch INTEGER NOT NULL DEFAULT 0);
";

/// Failure while starting a node or authenticating a hello.
#[derive(Debug, thiserror::Error)]
pub enum HandshakeError {
    #[error("another node is already running")]
    AlreadyRunning,
    #[error("peer authentication required")]
    AuthRequired,
    #[error("stale epoch")]
    StaleEpoch,
    #[error("different bot at the same epoch")]
    ConflictingBotAtEpoch,
    #[error("unsupported protocol version")]
    UnsupportedVersion,
    #[error("role forbidden")]
    RoleForbidden,
    #[error("connection closed")]
    ConnectionClosed,
    #[error(transparent)]
    Storage(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Database(#[from] rusqlite::Error),
    #[error(transparent)]
    Lock(#[from] noko_flock::FlockError),
    #[error("invalid persisted node state")]
    InvalidState,
}

fn database_path(root: &Path) -> PathBuf {
    root.join("mesh").join("mesh.sqlite")
}
fn open_database(root: &Path) -> Result<Connection, HandshakeError> {
    let dir = root.join("mesh");
    noko_fsafe::ensure_private_dir(&dir, &Default::default())?;
    let safe = noko_fsafe::Root::open(&dir, false, None)?;
    let (_created, _) = safe.open_lock_file("mesh.sqlite", 0o600)?;
    let _file = safe.open_private_writable_descriptor("mesh.sqlite")?;
    let db = Connection::open(database_path(root))?;
    db.busy_timeout(std::time::Duration::from_secs(5))?;
    db.execute_batch("PRAGMA foreign_keys=ON;")?;
    db.execute_batch(MIGRATION_SQL)?;
    Ok(db)
}

/// Holds the node lock for the lifetime of this process instance.
#[derive(Debug)]
pub struct NodeEpochGuard {
    _lock: LockFile,
    pub epoch: u64,
    pub bot_id: String,
}

/// Exclusively claim a node and persist its next epoch before returning.
pub fn start_node_epoch(app_root: &Path) -> Result<NodeEpochGuard, HandshakeError> {
    let dir = app_root.join("mesh");
    noko_fsafe::ensure_private_dir(&dir, &Default::default())?;
    let lock = LockFile::open(&dir.join("node.lock"))?;
    if !lock.try_lock(LockMode::Exclusive)? {
        return Err(HandshakeError::AlreadyRunning);
    }
    let mut db = open_database(app_root)?;
    let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let old: Option<i64> = tx
        .query_row("SELECT epoch FROM self_node WHERE singleton=1", [], |r| {
            r.get(0)
        })
        .optional()?;
    let next = old
        .unwrap_or(0)
        .checked_add(1)
        .ok_or(HandshakeError::InvalidState)?;
    let bot_id = uuid::Uuid::now_v7().to_string();
    tx.execute("INSERT INTO self_node(singleton,epoch,bot_id) VALUES(1,?1,?2) ON CONFLICT(singleton) DO UPDATE SET epoch=excluded.epoch,bot_id=excluded.bot_id", params![next, bot_id])?;
    tx.commit()?;
    Ok(NodeEpochGuard {
        _lock: lock,
        epoch: u64::try_from(next).map_err(|_| HandshakeError::InvalidState)?,
        bot_id,
    })
}

/// Durable peer enrollment and session bindings.
#[derive(Debug, Clone)]
pub struct HandshakeStore {
    root: PathBuf,
    /// Write connection, opened and migrated once; guards are never held
    /// across an `.await`.
    db: Arc<Mutex<OpenDb>>,
    /// Separate read connection so reads never queue behind a writer holding
    /// `BEGIN IMMEDIATE`.
    read_db: Arc<Mutex<OpenDb>>,
    role: NodeRole,
    env_id: String,
}
/// Connection plus the identity of the database file it was opened on.
#[derive(Debug)]
struct OpenDb {
    conn: Connection,
    file: Option<FileId>,
}

/// Device and inode of the database file; `None` where unavailable.
#[derive(Debug, PartialEq, Eq)]
struct FileId(u64, u64);

impl std::ops::Deref for OpenDb {
    type Target = Connection;
    fn deref(&self) -> &Connection {
        &self.conn
    }
}
impl std::ops::DerefMut for OpenDb {
    fn deref_mut(&mut self) -> &mut Connection {
        &mut self.conn
    }
}

fn file_id(root: &Path) -> Option<FileId> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let meta = std::fs::metadata(database_path(root)).ok()?;
        Some(FileId(meta.dev(), meta.ino()))
    }
    #[cfg(not(unix))]
    {
        let _ = root;
        None
    }
}

fn open_tracked(root: &Path) -> Result<OpenDb, HandshakeError> {
    let conn = open_database(root)?;
    Ok(OpenDb {
        conn,
        file: file_id(root),
    })
}

fn role_text(role: NodeRole) -> &'static str {
    match role {
        NodeRole::Main => "main",
        NodeRole::Sub => "sub",
    }
}
impl HandshakeStore {
    /// Lock the shared connection. The database file is checked by identity
    /// on every call, so a replaced or removed file is reopened (or fails)
    /// exactly as a per-call open would. A poisoned lock is recovered because
    /// every transaction is rolled back when its guard unwinds.
    fn conn(&self) -> Result<MutexGuard<'_, OpenDb>, HandshakeError> {
        self.lock_checked(&self.db)
    }
    /// Lock the read connection, with the same identity check as `conn`.
    fn read_conn(&self) -> Result<MutexGuard<'_, OpenDb>, HandshakeError> {
        self.lock_checked(&self.read_db)
    }
    fn lock_checked<'a>(
        &self,
        slot: &'a Mutex<OpenDb>,
    ) -> Result<MutexGuard<'a, OpenDb>, HandshakeError> {
        let mut guard = slot.lock().unwrap_or_else(PoisonError::into_inner);
        if file_id(&self.root) != guard.file {
            *guard = open_tracked(&self.root)?;
        }
        Ok(guard)
    }
    /// Open the store for the local environment.
    pub fn open(
        app_root: &Path,
        role: NodeRole,
        env_id: impl Into<String>,
    ) -> Result<Self, HandshakeError> {
        let db = open_tracked(app_root)?;
        let read_db = open_tracked(app_root)?;
        Ok(Self {
            root: app_root.to_owned(),
            db: Arc::new(Mutex::new(db)),
            read_db: Arc::new(Mutex::new(read_db)),
            role,
            env_id: env_id.into(),
        })
    }
    /// Enroll or update a peer identity and its role.
    pub fn enroll_peer(
        &self,
        env_id: &str,
        peer_id: &TailcatPeerId,
        role: NodeRole,
    ) -> Result<(), HandshakeError> {
        let mut db = self.conn()?;
        let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute("INSERT INTO peers(env_id,peer_id,role) VALUES(?1,?2,?3) ON CONFLICT(env_id) DO UPDATE SET peer_id=excluded.peer_id,role=excluded.role", params![env_id, peer_id.to_string(), role_text(role)])?;
        tx.execute(
            "INSERT OR IGNORE INTO peer_bindings(env_id,known_epoch) VALUES(?1,0)",
            [env_id],
        )?;
        tx.commit()?;
        Ok(())
    }
    /// Check whether a resolved transport identity is enrolled.
    pub fn is_enrolled(&self, peer: &TailcatPeerId) -> Result<bool, HandshakeError> {
        let db = self.read_conn()?;
        Ok(db
            .prepare_cached("SELECT 1 FROM peers WHERE peer_id=?1")?
            .query_row([peer.to_string()], |_| Ok(()))
            .optional()?
            .is_some())
    }
    /// Read the current binding for session fencing.
    pub fn binding(&self, env_id: &str) -> Result<Option<PeerBinding>, HandshakeError> {
        let db = self.read_conn()?;
        db.prepare_cached("SELECT active_bot,known_epoch FROM peer_bindings WHERE env_id=?1")?
            .query_row([env_id], |r| {
                Ok(PeerBinding {
                    env_id: env_id.to_owned(),
                    active_bot: r.get(0)?,
                    known_epoch: u64::try_from(r.get::<_, i64>(1)?).map_err(|e| {
                        rusqlite::Error::FromSqlConversionFailure(
                            1,
                            rusqlite::types::Type::Integer,
                            Box::new(e),
                        )
                    })?,
                })
            })
            .optional()
            .map_err(Into::into)
    }
    /// Publish a bundle while holding the same database write lock as session fencing.
    pub(crate) fn publish_bundle(
        &self,
        binding: &crate::bundle::ArtifactBinding,
        bot: &str,
        publish: impl FnOnce() -> std::io::Result<()>,
    ) -> std::io::Result<()> {
        let mut db = self.conn().map_err(std::io::Error::other)?;
        let tx = db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(std::io::Error::other)?;
        let epoch = i64::try_from(binding.epoch).map_err(std::io::Error::other)?;
        let attempt = i64::try_from(binding.attempt).map_err(std::io::Error::other)?;
        let current: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM peer_bindings WHERE env_id=?1 AND active_bot=?2 AND known_epoch=?3)",
            params![binding.peer, bot, epoch], |row| row.get(0),
        ).map_err(std::io::Error::other)?;
        if !current {
            return Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                "stale bundle session",
            ));
        }
        publish()?;
        tx.execute(
            "INSERT OR IGNORE INTO bundle_cache (digest,peer,epoch,topic,task,attempt) VALUES (?1,?2,?3,?4,?5,?6)",
            params![binding.digest, binding.peer, epoch, binding.topic, binding.task, attempt],
        ).map_err(std::io::Error::other)?;
        tx.commit().map_err(std::io::Error::other)
    }
    /// Authenticate, fence, and persist a peer's hello before returning a reply.
    pub fn handle_hello(
        &self,
        phase: &ConnPhase,
        auth_peer: &TailcatPeerId,
        hello: &HelloParams,
    ) -> Result<(ConnPhase, HelloResult), HandshakeError> {
        if !matches!(phase, ConnPhase::Unauthenticated) {
            return Err(HandshakeError::ConnectionClosed);
        }
        let mut db = self.conn()?;
        let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let peer: Option<(String, String, Option<String>, i64)> = tx.prepare_cached("SELECT p.peer_id,p.role,b.active_bot,b.known_epoch FROM peers p JOIN peer_bindings b ON b.env_id=p.env_id WHERE p.env_id=?1")?.query_row([&hello.env_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))).optional()?;
        let (expected, role, active, known) = peer.ok_or(HandshakeError::AuthRequired)?;
        if expected != auth_peer.to_string() {
            return Err(HandshakeError::AuthRequired);
        }
        let known = u64::try_from(known).map_err(|_| HandshakeError::InvalidState)?;
        if hello.epoch < known {
            return Err(HandshakeError::StaleEpoch);
        }
        if hello.epoch == known && active.as_ref().is_some_and(|bot| bot != &hello.bot_id) {
            return Err(HandshakeError::ConflictingBotAtEpoch);
        }
        if !hello.protocol_versions.contains(&2) {
            return Err(HandshakeError::UnsupportedVersion);
        }
        if role != role_text(hello.role) || self.role == hello.role {
            return Err(HandshakeError::RoleForbidden);
        }
        let epoch = i64::try_from(hello.epoch).map_err(|_| HandshakeError::InvalidState)?;
        tx.execute(
            "UPDATE peer_bindings SET active_bot=?1,known_epoch=?2 WHERE env_id=?3",
            params![hello.bot_id, epoch, hello.env_id],
        )?;
        let (own_epoch, own_bot): (i64, String) = tx.query_row(
            "SELECT epoch,bot_id FROM self_node WHERE singleton=1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        tx.commit()?;
        Ok((
            ConnPhase::Ready {
                version: 2,
                peer_env: hello.env_id.clone(),
                peer_bot: hello.bot_id.clone(),
                peer_epoch: hello.epoch,
            },
            HelloResult {
                version: 2,
                env_id: self.env_id.clone(),
                bot_id: own_bot,
                epoch: u64::try_from(own_epoch).map_err(|_| HandshakeError::InvalidState)?,
                role: self.role,
            },
        ))
    }
    /// Validate a reply using the same durable fencing rules as an incoming hello.
    pub fn validate_result(
        &self,
        phase: &ConnPhase,
        peer: &TailcatPeerId,
        result: &HelloResult,
    ) -> Result<ConnPhase, HandshakeError> {
        let hello = HelloParams {
            protocol_versions: vec![result.version],
            env_id: result.env_id.clone(),
            bot_id: result.bot_id.clone(),
            epoch: result.epoch,
            role: result.role,
        };
        self.handle_hello(phase, peer, &hello)
            .map(|(phase, _)| phase)
    }
}
