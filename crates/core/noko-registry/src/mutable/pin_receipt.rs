//! Durable attribution for origin-pinned definition updates.
//!
//! Journals without an operation remain readable. Older binaries reject journals
//! containing an operation instead of recovering them without attribution.
use super::{MutableError, replacement, store::hex};
use noko_fsafe::{FileKind, Root, SyncMode};
use serde::{Deserialize, Serialize};

/// The complete identity and inputs of one pinned publication.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PinOperation {
    pub operation_id: String,
    pub owner: String,
    pub session_id: String,
    pub execution_id: String,
    pub step_id: String,
    pub origin_id: String,
    pub base_revision: String,
    pub base_registry_digest: String,
    pub request_sha256: String,
    pub new_revision: String,
}

/// Evidence derived from a successfully published replacement journal.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PinReceipt {
    pub operation: PinOperation,
    pub transaction_id: String,
    pub workflow_id: String,
    pub after: String,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Envelope {
    receipt: PinReceipt,
    checksum: String,
}

fn path(op: &PinOperation) -> String {
    format!("{}.json", hex(op.operation_id.as_bytes()))
}
pub(super) fn validate(op: &PinOperation) -> Result<(), MutableError> {
    if op.operation_id.is_empty() || serde_json::to_vec(op)?.len() > 32768 {
        return Err(MutableError::Invalid);
    }
    Ok(())
}
fn encoded(receipt: &PinReceipt) -> Result<Vec<u8>, MutableError> {
    let checksum = hex(&serde_json::to_vec(receipt)?);
    Ok(serde_json::to_vec(&Envelope {
        receipt: receipt.clone(),
        checksum,
    })?)
}
pub(crate) fn read(state: &Root, op: &PinOperation) -> Result<Option<PinReceipt>, MutableError> {
    validate(op)?;
    if !replacement::exists(state, "receipts")? {
        return Ok(None);
    }
    let dir = state.open_dir("receipts")?;
    replacement::private_directory(&dir)?;
    let name = path(op);
    if !replacement::exists(&dir, &name)? {
        return Ok(None);
    }
    let info = dir.stat_at(&name)?.info;
    if info.kind != FileKind::Regular
        || info.uid != noko_fsafe::current_euid()
        || info.mode & 0o077 != 0
        || info.nlink != 1
    {
        return Err(MutableError::RecoveryRequired);
    }
    let raw = dir
        .read_file(&name, 65536)
        .map_err(|_| MutableError::RecoveryRequired)?;
    let envelope: Envelope =
        serde_json::from_slice(&raw).map_err(|_| MutableError::RecoveryRequired)?;
    if encoded(&envelope.receipt).map_err(|_| MutableError::RecoveryRequired)? != raw
        || path(&envelope.receipt.operation) != name
    {
        return Err(MutableError::RecoveryRequired);
    }
    if envelope.receipt.operation != *op {
        return Err(MutableError::OperationConflict);
    }
    Ok(Some(envelope.receipt))
}
pub(super) fn publish(state: &Root, receipt: &PinReceipt) -> Result<(), MutableError> {
    if let Some(existing) = read(state, &receipt.operation)? {
        return if existing == *receipt {
            Ok(())
        } else {
            Err(MutableError::RecoveryRequired)
        };
    }
    let dir = state.open_dir("receipts")?;
    if dir.names_at("")?.len() >= 4096 {
        return Err(MutableError::RecoveryRequired);
    }
    let tmp = format!("record-staging/{}.json", uuid::Uuid::new_v4());
    state.write_atomic(&tmp, &encoded(receipt)?, 0o600)?;
    state.rename_exclusive(&tmp, &format!("receipts/{}", path(&receipt.operation)))?;
    state
        .open_dir("record-staging")?
        .sync_dir(SyncMode::StandardFsync)?;
    dir.sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}
pub(crate) fn retire(state: &Root, op: &PinOperation) -> Result<(), MutableError> {
    if read(state, op)?.is_some() {
        let dir = state.open_dir("receipts")?;
        dir.unlink_at(&path(op))?;
        dir.sync_dir(SyncMode::StandardFsync)?;
    }
    Ok(())
}
