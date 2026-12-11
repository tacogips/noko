//! Durable, topic-authorized storage for drone output bodies.
use crate::ids::{AttemptId, DroneId, OutputRefId};
use crate::receipt::{DroneCompletionReceipt, ReceiptError};
use noko_fsafe::Root;
use noko_sqlitex::Database;
use noko_tasks::TopicId;
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::io::{self, Read, Write};
use std::path::Path;
use std::sync::Arc;

pub(crate) const MIGRATION_SQL: &str = "CREATE TABLE IF NOT EXISTS outputs (ref_id TEXT PRIMARY KEY, drone TEXT NOT NULL, attempt INTEGER NOT NULL, canonical_topic TEXT NOT NULL, sha256 TEXT NOT NULL, byte_len INTEGER NOT NULL, media_type TEXT NOT NULL, committed_at TEXT NOT NULL, UNIQUE(drone, attempt)); CREATE TABLE IF NOT EXISTS receipts (drone TEXT NOT NULL, attempt INTEGER NOT NULL, receipt_json TEXT NOT NULL, issued INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(drone, attempt));";

/// Default maximum output size.
pub const DEFAULT_MAX_BYTES: u64 = 64 * 1024 * 1024;
/// A caller's topic scope.
#[derive(Debug, Clone)]
pub enum AllowedTopics {
    All,
    Only(Vec<TopicId>),
}
/// Stored metadata. The canonical topic comes exclusively from storage.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredOutput {
    pub ref_id: OutputRefId,
    pub drone: DroneId,
    pub attempt: AttemptId,
    pub canonical_topic: TopicId,
    pub sha256: String,
    pub byte_len: u64,
    pub media_type: String,
    pub committed_at: String,
}
/// Output storage failure.
#[derive(Debug, thiserror::Error)]
pub enum OutputError {
    #[error(transparent)]
    Storage(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Sql(#[from] rusqlite::Error),
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Receipt(#[from] ReceiptError),
    #[error("output exceeds size limit")]
    TooLarge,
    #[error("invalid stored output metadata")]
    InvalidMetadata,
    #[error("output not found or not authorized")]
    Denied,
}
/// Storage rooted below a pinned, non-symlinked application directory.
pub struct OutputStore {
    root: Root,
    db: Database,
    clock: Arc<dyn noko_clock::Clock>,
}
impl OutputStore {
    /// Open output storage using a database previously initialized by the orchestrator.
    pub fn open(app_root: &Path, db: Database) -> Result<Self, OutputError> {
        Self::open_with_clock(app_root, db, Arc::new(noko_clock::SystemClock))
    }
    /// Open output storage with an injected clock.
    pub fn open_with_clock(
        app_root: &Path,
        db: Database,
        clock: Arc<dyn noko_clock::Clock>,
    ) -> Result<Self, OutputError> {
        let app = Root::open(app_root, true, None)?;
        let drones = open_or_create(&app, "drones")?;
        let root = open_or_create(&drones, "outputs")?;
        Ok(Self { root, db, clock })
    }
    /// Persist a body and its typed receipt atomically in the database.
    #[allow(clippy::too_many_arguments)]
    pub fn commit<R: Read>(
        &mut self,
        drone: DroneId,
        attempt: AttemptId,
        canonical_topic: &TopicId,
        media_type: &str,
        mut reader: R,
        max_bytes: u64,
        mut receipt: DroneCompletionReceipt,
    ) -> Result<OutputRefId, OutputError> {
        let attempt_num =
            i64::try_from(u64::from(attempt)).map_err(|_| OutputError::InvalidMetadata)?;
        if let Some(existing) = self
            .db
            .connection()
            .query_row(
                "SELECT ref_id FROM outputs WHERE drone=?1 AND attempt=?2",
                params![drone.to_string(), attempt_num],
                |row| row.get::<_, String>(0),
            )
            .optional()?
        {
            return existing.parse().map_err(|_| OutputError::InvalidMetadata);
        }
        if receipt.drone_id != drone || receipt.topic != *canonical_topic {
            return Err(OutputError::InvalidMetadata);
        }
        let (stage, sha256, byte_len) = Self::stage_output(&self.root, &mut reader, max_bytes)?;
        let result = (|| {
            let tx = self
                .db
                .connection_mut()
                .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            if let Some(existing) = tx
                .query_row(
                    "SELECT ref_id FROM outputs WHERE drone=?1 AND attempt=?2",
                    params![drone.to_string(), attempt_num],
                    |row| row.get::<_, String>(0),
                )
                .optional()?
            {
                return existing.parse().map_err(|_| OutputError::InvalidMetadata);
            }
            Self::publish_output(&self.root, &stage, &sha256, byte_len)?;
            let ref_id = OutputRefId::try_from(uuid::Uuid::now_v7())
                .map_err(|_| OutputError::InvalidMetadata)?;
            receipt.output_ref = ref_id;
            let receipt_json = receipt.to_bounded_json()?;
            let committed_at = self.clock.now().to_rfc3339();
            tx.execute(
                "INSERT INTO outputs VALUES (?1,?2,?3,?4,?5,?6,?7,?8)",
                params![
                    ref_id.to_string(),
                    drone.to_string(),
                    attempt_num,
                    canonical_topic.as_str(),
                    sha256,
                    i64::try_from(byte_len).map_err(|_| OutputError::TooLarge)?,
                    media_type,
                    committed_at
                ],
            )?;
            tx.execute(
                "INSERT INTO receipts(drone,attempt,receipt_json) VALUES (?1,?2,?3)",
                params![drone.to_string(), attempt_num, receipt_json],
            )?;
            tx.commit()?;
            Ok(ref_id)
        })();
        let _ = self.root.remove_file(&stage);
        result
    }
    /// Commit with the standard 64 MiB limit.
    pub fn commit_default<R: Read>(
        &mut self,
        drone: DroneId,
        attempt: AttemptId,
        canonical_topic: &TopicId,
        media_type: &str,
        reader: R,
        receipt: DroneCompletionReceipt,
    ) -> Result<OutputRefId, OutputError> {
        self.commit(
            drone,
            attempt,
            canonical_topic,
            media_type,
            reader,
            DEFAULT_MAX_BYTES,
            receipt,
        )
    }
    fn stage_output<R: Read>(
        root: &Root,
        reader: &mut R,
        max_bytes: u64,
    ) -> Result<(String, String, u64), OutputError> {
        let stage = format!(".stage-{}", uuid::Uuid::now_v7());
        let result = (|| {
            let (mut file, info) = root.open_lock_file(&stage, 0o600)?;
            if info.size != 0 {
                return Err(OutputError::InvalidMetadata);
            }
            let _checked = root.open_private_writable_descriptor(&stage)?;
            let mut digest = ring::digest::Context::new(&ring::digest::SHA256);
            let mut total = 0_u64;
            let mut buf = [0_u8; 16384];
            loop {
                let count = reader.read(&mut buf)?;
                if count == 0 {
                    break;
                }
                total = total
                    .checked_add(count as u64)
                    .ok_or(OutputError::TooLarge)?;
                if total > max_bytes {
                    return Err(OutputError::TooLarge);
                }
                digest.update(&buf[..count]);
                file.write_all(&buf[..count])?;
            }
            file.sync_all()?;
            let sha256 = digest
                .finish()
                .as_ref()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>();
            Ok((stage.clone(), sha256, total))
        })();
        if result.is_err() {
            let _ = root.remove_file(&stage);
        }
        result
    }
    fn publish_output(
        root: &Root,
        stage: &str,
        sha256: &str,
        total: u64,
    ) -> Result<(), OutputError> {
        let mut buf = [0_u8; 16384];
        if root.rename_exclusive(stage, sha256).is_err() {
            // Another attempt may have committed the same content. Verify it before reuse.
            let (mut existing, _, size) = root.open_bounded_reader(sha256, total)?;
            if size != total {
                return Err(OutputError::InvalidMetadata);
            }
            let mut verify = ring::digest::Context::new(&ring::digest::SHA256);
            loop {
                let n = existing.read(&mut buf)?;
                if n == 0 {
                    break;
                }
                verify.update(&buf[..n]);
            }
            if verify
                .finish()
                .as_ref()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>()
                != sha256
            {
                return Err(OutputError::InvalidMetadata);
            }
            root.remove_file(stage)?;
        }
        root.sync_dir(noko_fsafe::SyncMode::FullBarrier)?;
        Ok(())
    }
    /// Issue the committed receipt once, atomically.
    pub fn issue_receipt(
        &mut self,
        drone: DroneId,
        attempt: AttemptId,
    ) -> Result<Option<DroneCompletionReceipt>, OutputError> {
        let attempt_num =
            i64::try_from(u64::from(attempt)).map_err(|_| OutputError::InvalidMetadata)?;
        let tx = self
            .db
            .connection_mut()
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let json: Option<String> = tx.query_row("SELECT receipt_json FROM receipts WHERE drone=?1 AND attempt=?2 AND issued=0 AND EXISTS (SELECT 1 FROM outputs WHERE outputs.drone=receipts.drone AND outputs.attempt=receipts.attempt)", params![drone.to_string(), attempt_num], |row| row.get(0)).optional()?;
        let receipt = json.map(|v| serde_json::from_str(&v)).transpose()?;
        if receipt.is_some() {
            tx.execute(
                "UPDATE receipts SET issued=1 WHERE drone=?1 AND attempt=?2 AND issued=0",
                params![drone.to_string(), attempt_num],
            )?;
        }
        tx.commit()?;
        Ok(receipt)
    }
    /// Resolve a reference only when its stored topic is in scope.
    pub fn resolve_authorized(
        &self,
        scope: &AllowedTopics,
        id: OutputRefId,
    ) -> Result<Option<StoredOutput>, OutputError> {
        let row: Option<(String, i64, String, String, i64, String, String)> = self.db.connection().query_row("SELECT drone,attempt,canonical_topic,sha256,byte_len,media_type,committed_at FROM outputs WHERE ref_id=?1", [id.to_string()], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?))).optional()?;
        let Some((drone, attempt, topic, sha256, byte_len, media_type, committed_at)) = row else {
            return Ok(None);
        };
        let canonical_topic: TopicId = topic.parse().map_err(|_| OutputError::InvalidMetadata)?;
        if matches!(scope, AllowedTopics::Only(topics) if !topics.contains(&canonical_topic)) {
            return Ok(None);
        }
        Ok(Some(StoredOutput {
            ref_id: id,
            drone: drone.parse().map_err(|_| OutputError::InvalidMetadata)?,
            attempt: u64::try_from(attempt)
                .ok()
                .and_then(|a| a.try_into().ok())
                .ok_or(OutputError::InvalidMetadata)?,
            canonical_topic,
            sha256,
            byte_len: u64::try_from(byte_len).map_err(|_| OutputError::InvalidMetadata)?,
            media_type,
            committed_at,
        }))
    }
    /// Authorize the entire set, returning no partial success.
    pub fn authorize_followups(
        &self,
        scope: &AllowedTopics,
        refs: &[OutputRefId],
    ) -> Result<Option<Vec<StoredOutput>>, OutputError> {
        let mut outputs = Vec::with_capacity(refs.len());
        for &id in refs {
            match self.resolve_authorized(scope, id)? {
                Some(output) => outputs.push(output),
                None => return Ok(None),
            }
        }
        Ok(Some(outputs))
    }
    /// Read a bounded range of a committed output.
    ///
    /// Callers must first authorize the reference for their topic scope with
    /// [`Self::resolve_authorized`] or [`Self::authorize_followups`].
    pub fn read_range(
        &self,
        id: OutputRefId,
        offset: u64,
        len: usize,
    ) -> Result<Vec<u8>, OutputError> {
        let output = self
            .resolve_authorized(&AllowedTopics::All, id)?
            .ok_or(OutputError::Denied)?;
        let (mut reader, _, _) = self
            .root
            .open_bounded_reader(&output.sha256, output.byte_len)?;
        io::copy(&mut reader.by_ref().take(offset), &mut io::sink())?;
        let mut bytes = Vec::new();
        reader.take(len as u64).read_to_end(&mut bytes)?;
        Ok(bytes)
    }
}
fn open_or_create(parent: &Root, name: &str) -> Result<Root, OutputError> {
    if parent.open_dir(name).is_err() {
        parent.mkdir_at(name, 0o700)?;
        parent.sync_dir(noko_fsafe::SyncMode::FullBarrier)?;
    }
    let root = parent.open_dir(name)?;
    let info = parent.stat_at(name)?.info;
    noko_fsafe::check_owner_policy(
        &info,
        &noko_fsafe::OwnerCheck {
            want_dir: true,
            require_single_link: false,
            allowed_perm: Some(0o700),
        },
        noko_fsafe::current_euid(),
    )?;
    if info.identity != root.identity() {
        return Err(noko_fsafe::FsafeError::IdentityChanged.into());
    }
    Ok(root)
}
