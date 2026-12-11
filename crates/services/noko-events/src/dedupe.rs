//! Bounded durable event identifiers, scoped to a source and event root.
use crate::{EventError, receipts::ReceiptLog};
use std::{
    collections::{HashSet, VecDeque},
    io::{Seek, Write},
    path::Path,
};

const MAX_SEEN: usize = 10_000;
const MAX_LOG_BYTES: u64 = 64 * 1024 * 1024;

/// Root-relative filename for a source's deduplication log.
pub fn path_for_source(source_id: &str) -> String {
    use std::fmt::Write as _;
    let digest = ring::digest::digest(&ring::digest::SHA256, source_id.as_bytes());
    let mut path = String::from("dedupe-");
    for byte in digest.as_ref() {
        let _ = write!(path, "{byte:02x}");
    }
    path.push_str(".jsonl");
    path
}

/// A bounded FIFO seen-set with optional durable storage.
#[derive(Default)]
pub struct SeenSet {
    keys: HashSet<String>,
    order: VecDeque<String>,
    storage: Option<(noko_fsafe::Root, String)>,
    rebuild: bool,
    corrupt: bool,
    appended: usize,
}
impl SeenSet {
    /// Load durable entries and merge settled receipts for this source.
    pub fn open(
        root: &Path,
        source_id: &str,
        receipts: Option<&ReceiptLog>,
    ) -> Result<Self, EventError> {
        let root = noko_fsafe::Root::open(root, true, None)?;
        let path = path_for_source(source_id);
        let mut seen = Self::default();
        match root.read_file(&path, MAX_LOG_BYTES) {
            Ok(data) => {
                let parsed = if data.is_empty() || data.last() == Some(&b'\n') {
                    data.split(|b| *b == b'\n')
                        .filter(|line| !line.is_empty())
                        .map(serde_json::from_slice::<String>)
                        .collect::<Result<Vec<_>, _>>()
                } else {
                    Err(<serde_json::Error as serde::de::Error>::custom(
                        "truncated dedupe log",
                    ))
                };
                match parsed {
                    Ok(keys) => {
                        seen.appended = keys.len();
                        for key in keys {
                            seen.remember(key);
                        }
                    }
                    Err(_) => {
                        seen.rebuild = true;
                        seen.corrupt = true;
                    }
                }
            }
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                seen.rebuild = true
            }
            Err(noko_fsafe::FsafeError::TooLarge) => {
                seen.rebuild = true;
                seen.corrupt = true;
            }
            Err(error) => return Err(error.into()),
        }
        if let Some(receipts) = receipts {
            match receipts.read_all() {
                Ok(entries) => {
                    for receipt in entries {
                        if receipt.envelope.source_id == source_id
                            && !matches!(&receipt.outcome, crate::DispatchOutcome::Skipped { reason } if reason == "read-only mode")
                            && !seen.contains(&receipt.event_id)
                        {
                            seen.remember(receipt.event_id);
                            seen.rebuild = true;
                        }
                    }
                }
                Err(EventError::Filesystem(noko_fsafe::FsafeError::Io { source, .. }))
                    if source.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(error),
            }
        }
        seen.storage = Some((root, path));
        Ok(seen)
    }
    pub fn contains(&self, key: &str) -> bool {
        self.keys.contains(key)
    }
    pub(crate) fn remember(&mut self, key: String) {
        if self.keys.insert(key.clone()) {
            self.order.push_back(key);
            if self.order.len() > MAX_SEEN
                && let Some(old) = self.order.pop_front()
            {
                self.keys.remove(&old);
            }
        }
    }
    /// Rebuild a missing or corrupt log on the first writable operation.
    pub fn prepare(&mut self) -> Result<(), EventError> {
        if let Some((root, path)) = &self.storage
            && (self.rebuild || self.appended >= MAX_SEEN * 2)
        {
            if self.corrupt {
                let quarantine = format!(
                    "{path}.corrupt-{}",
                    chrono::Utc::now().timestamp_nanos_opt().unwrap_or_default()
                );
                root.rename_exclusive(path, &quarantine)?;
                self.corrupt = false;
            }
            let mut bytes = Vec::new();
            for entry in &self.order {
                serde_json::to_writer(&mut bytes, entry)?;
                bytes.push(b'\n');
            }
            root.write_atomic(path, &bytes, 0o600)?;
            self.appended = self.order.len();
            self.rebuild = false;
        }
        Ok(())
    }
    /// Record an identifier after dispatch has settled.
    pub fn insert(&mut self, key: String) -> Result<(), EventError> {
        if self.contains(&key) {
            return Ok(());
        }
        let result = (|| {
            self.prepare()?;
            if let Some((root, path)) = &self.storage {
                let (mut file, _) = root.open_lock_file(path, 0o600)?;
                file.lock()?;
                file.seek(std::io::SeekFrom::End(0))?;
                serde_json::to_writer(&mut file, &key)?;
                file.write_all(b"\n")?;
                file.sync_all()?;
                self.appended += 1;
            }
            Ok(())
        })();
        self.remember(key);
        if result.is_err() {
            self.rebuild = true;
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn dedupe_window_evicts_oldest() {
        let mut seen = SeenSet::default();
        for i in 0..=MAX_SEEN {
            seen.insert(i.to_string()).unwrap();
        }
        assert!(!seen.contains("0"));
        assert!(seen.contains(&MAX_SEEN.to_string()));
    }

    #[test]
    fn dedupe_stored_window_compacts_and_survives_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let path = root.join(path_for_source("source"));
        // Simulate an append log at the compaction threshold without 20,000 fsyncs.
        let mut data = Vec::new();
        for i in 0..MAX_SEEN * 2 {
            serde_json::to_writer(&mut data, &i.to_string()).unwrap();
            data.push(b'\n');
        }
        std::fs::write(&path, data).unwrap();
        let mut seen = SeenSet::open(&root, "source", None).unwrap();
        seen.insert((MAX_SEEN * 2).to_string()).unwrap();
        let reopened = SeenSet::open(&root, "source", None).unwrap();
        assert!(!reopened.contains("0"));
        assert!(!reopened.contains(&MAX_SEEN.to_string()));
        assert!(reopened.contains(&(MAX_SEEN * 2).to_string()));
        assert_eq!(
            std::fs::read(&path)
                .unwrap()
                .split(|byte| *byte == b'\n')
                .count()
                - 1,
            MAX_SEEN + 1
        );
    }
}
