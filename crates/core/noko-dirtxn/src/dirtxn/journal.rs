//! Append-only generation journal storage.
use super::{TxnPhase, validate_transition};
use noko_fsafe::{FileKind, FsafeError, Root, SyncMode};
use serde_json::Value;
use std::fmt::Write as _;

/// A malformed or unsafe generation journal.
#[derive(Debug, thiserror::Error)]
pub enum JournalError {
    #[error("invalid generation journal")]
    Invalid,
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}
fn hash(bytes: &[u8]) -> String {
    let mut result = String::with_capacity(64);
    for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
        let _ = write!(&mut result, "{byte:02x}");
    }
    result
}
fn phase(value: &Value) -> Option<(&str, TxnPhase)> {
    let text = value.get("phase")?.as_str()?;
    let phase = match text {
        "preparing" => TxnPhase::Preparing,
        "prepared" => TxnPhase::Prepared,
        "committing" => TxnPhase::Committing,
        "liveMoved" => TxnPhase::LiveMoved,
        "published" => TxnPhase::Published,
        "committed" => TxnPhase::Committed,
        "failed" => TxnPhase::Failed,
        "recovered" => TxnPhase::Recovered,
        _ => return None,
    };
    Some((text, phase))
}
fn transition(previous: &Value, next: &Value) -> bool {
    let (Some((_, from)), Some((_, to))) = (phase(previous), phase(next)) else {
        return false;
    };
    let (Some(mut old), Some(mut new)) = (previous.as_object().cloned(), next.as_object().cloned())
    else {
        return false;
    };
    let old_verification = old.remove("verification");
    let new_verification = new.remove("verification");
    let old_diagnostics = old.remove("diagnostics");
    let new_diagnostics = new.remove("diagnostics");
    old.remove("phase");
    new.remove("phase");
    let diagnostics_ok = match (old_diagnostics, new_diagnostics) {
        (Some(Value::Array(a)), Some(Value::Array(b))) => b.starts_with(&a),
        _ => false,
    };
    validate_transition(from, to)
        && old == new
        && diagnostics_ok
        && (old_verification == new_verification
            || (from == TxnPhase::Preparing
                && old_verification == Some(Value::Null)
                && new_verification.as_ref().is_some_and(|v| !v.is_null())))
}
/// A journal rooted at an already-open generation directory.
pub struct GenerationJournalStore {
    root: Root,
}
impl GenerationJournalStore {
    /// Use a descriptor-pinned directory for generation storage.
    pub fn new(root: Root) -> Self {
        Self { root }
    }
    /// Read and validate the whole published chain without modifying storage.
    ///
    /// Staging directories are ignored: a reader holds no lock and cannot tell an
    /// abandoned one from a concurrent writer's.
    pub fn read(&self) -> Result<Vec<Value>, JournalError> {
        let mut records = Vec::new();
        for name in self.root.names_at("")? {
            if name.starts_with(".tmp-") {
                continue;
            }
            let dir = self.root.open_dir(&name)?;
            let dir_info = self.root.stat_at(&name)?.info;
            if dir_info.kind != FileKind::Directory
                || dir_info.mode & 0o777 != 0o555
                || dir.names_at("")? != ["record.json", "record.sha256"]
            {
                return Err(JournalError::Invalid);
            }
            for file in ["record.json", "record.sha256"] {
                let info = dir.stat_at(file)?.info;
                if info.kind != FileKind::Regular || info.mode & 0o777 != 0o444 || info.nlink != 1 {
                    return Err(JournalError::Invalid);
                }
            }
            let bytes = dir.read_file("record.json", 1024 * 1024)?;
            let sidecar = dir.read_file("record.sha256", 65)?;
            if sidecar != format!("{}\n", hash(&bytes)).as_bytes() {
                return Err(JournalError::Invalid);
            }
            let mut record: Value = serde_json::from_slice(&bytes)?;
            record.sort_all_objects();
            let (text, current_phase) = phase(&record).ok_or(JournalError::Invalid)?;
            if serde_json::to_vec(&record)? != bytes
                || name != format!("{:08}-{text}", records.len() + 1)
            {
                return Err(JournalError::Invalid);
            }
            if let Some(previous) = records.last() {
                if !transition(previous, &record) {
                    return Err(JournalError::Invalid);
                }
            } else if current_phase != TxnPhase::Preparing
                || record.get("verification") != Some(&Value::Null)
                || !record.get("diagnostics").is_some_and(Value::is_array)
            {
                return Err(JournalError::Invalid);
            }
            records.push(record);
        }
        Ok(records)
    }
    /// Publish a canonical record with one exclusive rename after sealing and syncing.
    pub fn append<F>(&self, record: &Value, after_payload: F) -> Result<(), JournalError>
    where
        F: FnOnce() -> Result<(), JournalError>,
    {
        let chain = self.read()?;
        let (name, p) = phase(record).ok_or(JournalError::Invalid)?;
        if let Some(previous) = chain.last() {
            if !transition(previous, record) {
                return Err(JournalError::Invalid);
            }
        } else if p != TxnPhase::Preparing
            || record.get("verification") != Some(&Value::Null)
            || !record.get("diagnostics").is_some_and(Value::is_array)
        {
            return Err(JournalError::Invalid);
        }
        let mut canonical = record.clone();
        canonical.sort_all_objects();
        let bytes = serde_json::to_vec(&canonical)?;
        let temporary = format!(".tmp-{}", uuid::Uuid::new_v4());
        self.root.mkdir_at(&temporary, 0o755)?;
        let stage = self.root.open_dir(&temporary)?;
        stage.write_atomic("record.json", &bytes, 0o644)?;
        after_payload()?;
        stage.write_atomic(
            "record.sha256",
            format!("{}\n", hash(&bytes)).as_bytes(),
            0o644,
        )?;
        stage.seal_readonly()?;
        stage.sync_tree("", SyncMode::StandardFsync)?;
        if stage.stat_at("")?.info.mode & 0o777 != 0o555
            || stage.stat_at("record.json")?.info.mode & 0o777 != 0o444
            || stage.stat_at("record.sha256")?.info.mode & 0o777 != 0o444
        {
            return Err(JournalError::Invalid);
        }
        self.root
            .rename_exclusive(&temporary, &format!("{:08}-{name}", chain.len() + 1))?;
        self.root.sync_dir(SyncMode::StandardFsync)?;
        Ok(())
    }
}

#[cfg(test)]
mod canonical_tests {
    use super::*;
    #[test]
    fn journal_record_uses_feature_off_bytes() {
        let dir = tempfile::tempdir().unwrap();
        let root = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
        let store = GenerationJournalStore::new(root);
        let value: Value = serde_json::from_str(
            r#"{"phase":"preparing","verification":null,"diagnostics":[],"nested":{"z":1,"a":2}}"#,
        )
        .unwrap();
        store.append(&value, || Ok(())).unwrap();
        let bytes = std::fs::read(dir.path().join("00000001-preparing/record.json")).unwrap();
        assert_eq!(
            bytes,
            br#"{"diagnostics":[],"nested":{"a":2,"z":1},"phase":"preparing","verification":null}"#
        );
        assert_eq!(store.read().unwrap(), vec![value]);
    }
}
