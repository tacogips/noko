//! Pinned, fail-closed paired marker cleanup.
use noko_fsafe::{FileKind, FsafeError, Root, SyncMode};
use std::fmt::Write as _;

/// Physical state of a marker and its digest sidecar.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PhysicalMarkerState {
    Absent,
    Complete,
    SidecarOnly(String),
    RecordOnly,
    NonRegular,
}

/// Marker cleanup failure.
#[derive(Debug, thiserror::Error)]
pub enum CleanupError {
    #[error("ambiguous marker state")]
    NoActionAmbiguous,
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}

fn sha256(bytes: &[u8]) -> String {
    let digest = ring::digest::digest(&ring::digest::SHA256, bytes);
    let mut result = String::with_capacity(64);
    for byte in digest.as_ref() {
        let _ = write!(&mut result, "{byte:02x}");
    }
    result
}
fn regular(root: &Root, name: &str) -> Result<Option<bool>, FsafeError> {
    match root.stat_at(name) {
        Ok(info) => Ok(Some(info.info.kind == FileKind::Regular)),
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            Ok(None)
        }
        Err(err) => Err(err),
    }
}
fn read_digest(root: &Root, name: &str) -> Result<String, CleanupError> {
    let bytes = root.read_file(name, 65)?;
    if bytes.len() != 65
        || bytes[64] != b'\n'
        || !bytes[..64]
            .iter()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(b))
    {
        return Err(CleanupError::NoActionAmbiguous);
    }
    String::from_utf8(bytes[..64].to_vec()).map_err(|_| CleanupError::NoActionAmbiguous)
}

/// A marker parent held by a pinned directory descriptor.
pub struct PinnedRecordCleanup {
    root: Root,
    record: String,
    sidecar: String,
}
impl PinnedRecordCleanup {
    /// Pin the parent and identify a single marker leaf.
    pub fn new(root: Root, record: &str) -> Result<Self, CleanupError> {
        if record.is_empty()
            || record == "."
            || record == ".."
            || record.contains('/')
            || record.contains('\\')
        {
            return Err(CleanupError::NoActionAmbiguous);
        }
        Ok(Self {
            root,
            record: record.into(),
            sidecar: format!("{record}.sha256"),
        })
    }
    /// Classify without modifying either marker.
    pub fn classify(&self) -> Result<PhysicalMarkerState, CleanupError> {
        let record = regular(&self.root, &self.record)?;
        let sidecar = regular(&self.root, &self.sidecar)?;
        match (record, sidecar) {
            (None, None) => Ok(PhysicalMarkerState::Absent),
            (Some(false), _) | (_, Some(false)) => Ok(PhysicalMarkerState::NonRegular),
            (Some(true), None) => Ok(PhysicalMarkerState::RecordOnly),
            (None, Some(true)) => Ok(PhysicalMarkerState::SidecarOnly(read_digest(
                &self.root,
                &self.sidecar,
            )?)),
            (Some(true), Some(true)) => Ok(PhysicalMarkerState::Complete),
        }
    }
    /// Read only a complete, digest-verified canonical JSON marker.
    pub fn read_canonical(&self) -> Result<Vec<u8>, CleanupError> {
        if self.classify()? != PhysicalMarkerState::Complete {
            return Err(CleanupError::NoActionAmbiguous);
        }
        let record = self.root.read_file(&self.record, 1024 * 1024)?;
        let mut value: serde_json::Value = serde_json::from_slice(&record)?;
        value.sort_all_objects();
        if serde_json::to_vec(&value)? != record
            || sha256(&record) != read_digest(&self.root, &self.sidecar)?
        {
            return Err(CleanupError::NoActionAmbiguous);
        }
        Ok(record)
    }
    /// Remove a marker only after exactly one authenticated terminal journal yields its canonical bytes.
    /// The caller holds the target lock and authenticates each candidate journal and its live tree.
    /// The hook executes after record unlink and before sidecar unlink.
    pub fn remove_authenticated_terminal<F>(
        &self,
        candidates: &[Vec<u8>],
        after_record: F,
    ) -> Result<(), CleanupError>
    where
        F: FnOnce() -> Result<(), CleanupError>,
    {
        let state = self.classify()?;
        if state == PhysicalMarkerState::Absent {
            return Ok(());
        }
        let digest = match &state {
            PhysicalMarkerState::Complete => {
                let record = self.read_canonical()?;
                sha256(&record)
            }
            PhysicalMarkerState::SidecarOnly(digest) => digest.clone(),
            _ => return Err(CleanupError::NoActionAmbiguous),
        };
        if candidates
            .iter()
            .filter(|candidate| sha256(candidate) == digest)
            .count()
            != 1
        {
            return Err(CleanupError::NoActionAmbiguous);
        }
        if state == PhysicalMarkerState::Complete {
            self.root.unlink_at(&self.record)?;
            after_record()?;
        }
        self.root.unlink_at(&self.sidecar)?;
        self.root.sync_dir(SyncMode::StandardFsync)?;
        Ok(())
    }
}

#[cfg(test)]
mod canonical_tests {
    use super::*;
    #[test]
    fn marker_requires_feature_off_bytes() {
        let dir = tempfile::tempdir().unwrap();
        let root = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
        let bytes = br#"{"a":{"a":2,"z":1},"z":3}"#;
        root.write_atomic("active.json", bytes, 0o600).unwrap();
        root.write_atomic(
            "active.json.sha256",
            format!("{}\n", sha256(bytes)).as_bytes(),
            0o600,
        )
        .unwrap();
        let marker = PinnedRecordCleanup::new(root, "active.json").unwrap();
        assert_eq!(marker.read_canonical().unwrap(), bytes);
        let noncanonical = br#"{"z":3,"a":{"z":1,"a":2}}"#;
        marker
            .root
            .write_atomic("active.json", noncanonical, 0o600)
            .unwrap();
        marker
            .root
            .write_atomic(
                "active.json.sha256",
                format!("{}\n", sha256(noncanonical)).as_bytes(),
                0o600,
            )
            .unwrap();
        assert!(marker.read_canonical().is_err());
    }
}
