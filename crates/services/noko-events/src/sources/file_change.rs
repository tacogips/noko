//! Bounded file snapshot polling.
use crate::EventError;
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    time::SystemTime,
};
#[derive(Debug, Clone, PartialEq, Eq)]
struct Entry {
    modified: Option<SystemTime>,
    size: u64,
    digest: Vec<u8>,
}
pub struct FileSnapshot {
    files: BTreeMap<PathBuf, Entry>,
    limit: usize,
    initialized: bool,
}
impl FileSnapshot {
    pub fn new(limit: usize) -> Self {
        Self {
            files: BTreeMap::new(),
            limit,
            initialized: false,
        }
    }
    pub fn poll(&mut self, root: &Path) -> Result<Vec<PathBuf>, EventError> {
        let safe = noko_fsafe::Root::open(root, true, None)?;
        self.poll_root(&safe)
    }
    pub fn poll_root(&mut self, safe: &noko_fsafe::Root) -> Result<Vec<PathBuf>, EventError> {
        self.poll_root_cancellable(safe, || false)
    }
    pub fn poll_root_cancellable(
        &mut self,
        safe: &noko_fsafe::Root,
        cancelled: impl Fn() -> bool,
    ) -> Result<Vec<PathBuf>, EventError> {
        let Some(entries) = safe.inventory_bounded(self.limit)? else {
            eprintln!("file-change inventory exceeds limit; skipping poll");
            return Ok(Vec::new());
        };
        let mut next = BTreeMap::new();
        let mut changed = Vec::new();
        for entry in entries {
            if cancelled() {
                return Ok(Vec::new());
            }
            if entry.info.kind != noko_fsafe::FileKind::Regular {
                continue;
            }
            let path = PathBuf::from(&entry.path);
            let metadata = match safe.stat_at(&entry.path) {
                Ok(metadata) => metadata,
                Err(error) => {
                    eprintln!("file-change skipped {}: {error}", entry.path);
                    if let Some(previous) = self.files.get(&path) {
                        next.insert(path, previous.clone());
                    }
                    continue;
                }
            };
            let modified = Some(
                SystemTime::UNIX_EPOCH
                    + std::time::Duration::from_nanos(metadata.mtime_ns.max(0) as u64),
            );
            let previous = self.files.get(&path);
            if metadata.info.size > 64 * 1024 * 1024 {
                eprintln!("file-change file exceeds size limit; skipping");
                if let Some(previous) = previous {
                    next.insert(path, previous.clone());
                }
                continue;
            }
            let digest = if let Some(previous) =
                previous.filter(|p| p.modified == modified && p.size == metadata.info.size)
            {
                previous.digest.clone()
            } else {
                let data = match safe.read_file_at_identity(
                    &entry.path,
                    64 * 1024 * 1024,
                    metadata.info.identity,
                ) {
                    Ok(data) => data,
                    Err(error) => {
                        eprintln!("file-change skipped {}: {error}", entry.path);
                        if let Some(previous) = previous {
                            next.insert(path, previous.clone());
                        }
                        continue;
                    }
                };
                ring::digest::digest(&ring::digest::SHA256, &data)
                    .as_ref()
                    .to_vec()
            };
            let current = Entry {
                modified,
                size: metadata.info.size,
                digest,
            };
            if self.initialized && previous != Some(&current) {
                changed.push(path.clone());
            }
            next.insert(path, current);
        }
        if self.initialized {
            changed.extend(
                self.files
                    .keys()
                    .filter(|path| !next.contains_key(*path))
                    .cloned(),
            );
        }
        self.initialized = true;
        self.files = next;
        Ok(changed)
    }
}
