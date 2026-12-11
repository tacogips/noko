//! Durable JSONL receipts, confined to the event root.
use crate::{EventError, EventReceipt};
use std::{
    io::{Read, Write},
    path::Path,
    sync::Mutex,
};
pub struct ReceiptLog {
    root: noko_fsafe::Root,
    path: String,
    lock: Mutex<()>,
}
impl ReceiptLog {
    pub fn open(root: &Path, path: &str) -> Result<Self, EventError> {
        if !noko_fsafe::valid_rel(path) {
            return Err(EventError::Invalid("invalid receipt path".into()));
        }
        let root = noko_fsafe::Root::open(root, true, None)?;
        let (parent, _) = noko_fsafe::split_leaf(path)?;
        root.open_dir(&parent)?;
        Ok(Self {
            root,
            path: path.into(),
            lock: Mutex::new(()),
        })
    }
    pub fn append(&self, receipt: &EventReceipt) -> Result<(), EventError> {
        let _guard = self
            .lock
            .lock()
            .map_err(|_| EventError::Invalid("receipt lock poisoned".into()))?;
        let (mut file, _) = self.root.open_lock_file(&self.path, 0o600)?;
        file.lock()?;
        let mut line = serde_json::to_vec(receipt)?;
        line.push(b'\n');
        use std::io::Seek;
        file.seek(std::io::SeekFrom::End(0))?;
        file.write_all(&line)?;
        file.sync_all()?;
        Ok(())
    }
    pub fn read_all(&self) -> Result<Vec<EventReceipt>, EventError> {
        let stat = self.root.stat_at(&self.path)?;
        let fd = self.root.open_readonly_descriptor_at_identity(
            &self.path,
            64 * 1024 * 1024,
            stat.info.identity,
        )?;
        let file = std::fs::File::from(fd);
        file.lock_shared()?;
        let mut data = Vec::new();
        file.take(64 * 1024 * 1024 + 1).read_to_end(&mut data)?;
        if data.len() > 64 * 1024 * 1024 {
            return Err(EventError::Invalid("receipt log exceeds limit".into()));
        }
        data.split(|b| *b == b'\n')
            .filter(|line| !line.is_empty())
            .map(|line| serde_json::from_slice(line).map_err(Into::into))
            .collect()
    }
}
