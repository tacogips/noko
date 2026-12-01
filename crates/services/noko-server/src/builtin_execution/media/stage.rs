//! Private host-owned input staging for future seekable media routes.
//!
//! A fresh, identity-checked read-only descriptor API is still required before
//! this stage can be passed to a child process.
use super::MediaArtifactReference;
use noko_fsafe::{FileKind, Identity, Root, SyncMode, current_euid};
use noko_session::AdapterError;
use ring::digest::{Context, SHA256};
use std::{
    io::{Read, Write},
    os::{fd::OwnedFd, unix::fs::MetadataExt},
    path::Path,
    sync::Arc,
};

fn invalid() -> AdapterError {
    AdapterError("media input staging failed".into())
}

/// A private directory retained by process custody until shutdown is proven.
pub(super) struct BatchStage {
    parent: Arc<Root>,
    name: String,
    root: Root,
    identity: Identity,
    work_identity: Option<Identity>,
    input_identity: Option<Identity>,
}

pub(super) struct InputPin {
    pub identity: Identity,
    pub size: u64,
    pub sha256: String,
}

impl BatchStage {
    pub fn create(parent: Arc<Root>) -> Result<Self, AdapterError> {
        let name = format!(".media-stage-{}", uuid::Uuid::new_v4());
        parent.mkdir_at(&name, 0o700).map_err(|_| invalid())?;
        let root = parent.open_dir(&name).map_err(|_| invalid())?;
        let info = root.stat_at("").map_err(|_| invalid())?.info;
        let mut stage = Self {
            parent,
            name,
            root,
            identity: info.identity,
            work_identity: None,
            input_identity: None,
        };
        if info.kind != FileKind::Directory
            || info.uid != current_euid()
            || info.mode & 0o777 != 0o700
            || stage.root.has_extended_acl().map_err(|_| invalid())?
        {
            return Err(invalid());
        }
        stage.root.mkdir_at("work", 0o700).map_err(|_| invalid())?;
        let work = stage.root.open_dir("work").map_err(|_| invalid())?;
        let work_info = work.stat_at("").map_err(|_| invalid())?.info;
        stage.work_identity = Some(work_info.identity);
        if work_info.kind != FileKind::Directory
            || work_info.uid != current_euid()
            || work_info.mode & 0o777 != 0o700
            || work.has_extended_acl().map_err(|_| invalid())?
        {
            return Err(invalid());
        }
        Ok(stage)
    }

    pub fn work_path(&self, parent: &Path) -> std::path::PathBuf {
        parent.join(&self.name).join("work")
    }

    pub fn replace_input(&mut self, bytes: &[u8]) -> Result<InputPin, AdapterError> {
        let old = self.input_identity.ok_or_else(invalid)?;
        if !self
            .root
            .stat_at("input")
            .is_ok_and(|s| s.info.identity == old && s.info.nlink == 1)
        {
            return Err(invalid());
        }
        self.root.unlink_at("input").map_err(|_| invalid())?;
        self.input_identity = None;
        self.root
            .write_atomic_without_acl("input", bytes, 0o600)
            .map_err(|_| invalid())?;
        let info = self.root.stat_at("input").map_err(|_| invalid())?.info;
        self.input_identity = Some(info.identity);
        Ok(InputPin {
            identity: info.identity,
            size: bytes.len() as u64,
            sha256: ring::digest::digest(&SHA256, bytes)
                .as_ref()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect(),
        })
    }

    /// Open a new file description so child seeks cannot affect another child.
    pub fn child_input_fd(&self, pin: &InputPin) -> Result<OwnedFd, AdapterError> {
        if self.input_identity != Some(pin.identity) {
            return Err(invalid());
        }
        let fd = self
            .root
            .open_readonly_descriptor_at_identity("input", pin.size, pin.identity)
            .map_err(|_| invalid())?;
        let file = std::fs::File::from(fd);
        if file.metadata().map_err(|_| invalid())?.len() != pin.size {
            return Err(invalid());
        }
        Ok(file.into())
    }

    /// Copy the exact bytes of a host-bound artifact into the private stage.
    pub fn copy_input(
        &mut self,
        source_root: &Root,
        source_path: &Path,
        reference: &MediaArtifactReference,
        max_bytes: u64,
    ) -> Result<InputPin, AdapterError> {
        self.copy_input_checked(source_root, source_path, reference, max_bytes, || true)
    }

    /// Check the caller's cancellation and deadline between bounded copy operations.
    pub fn copy_input_checked(
        &mut self,
        source_root: &Root,
        source_path: &Path,
        reference: &MediaArtifactReference,
        max_bytes: u64,
        mut active: impl FnMut() -> bool,
    ) -> Result<InputPin, AdapterError> {
        if !active() {
            return Err(invalid());
        }
        if self.input_identity.is_some()
            || reference.file_path.parent() != Some(source_path)
            || source_path.canonicalize().ok().as_deref() != Some(source_path)
            || Root::open(source_path, true, None)
                .map_err(|_| invalid())?
                .identity()
                != source_root.identity()
            || reference.byte_length == 0
            || reference.byte_length > max_bytes
        {
            return Err(invalid());
        }
        let name = reference
            .file_path
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or_else(invalid)?;
        let (mut reader, _, size) = source_root
            .open_bounded_reader(name, max_bytes)
            .map_err(|_| invalid())?;
        if size != reference.byte_length {
            return Err(invalid());
        }
        self.root
            .write_atomic_without_acl("input", &[], 0o600)
            .map_err(|_| invalid())?;
        let info = self.root.stat_at("input").map_err(|_| invalid())?.info;
        self.input_identity = Some(info.identity);
        let fd = self
            .root
            .open_private_writable_descriptor("input")
            .map_err(|_| invalid())?;
        let mut output = std::fs::File::from(fd);
        let metadata = output.metadata().map_err(|_| invalid())?;
        if metadata.dev() != info.identity.dev || metadata.ino() != info.identity.ino {
            return Err(invalid());
        }
        let mut hash = Context::new(&SHA256);
        let mut copied = 0u64;
        let mut buffer = [0u8; 64 * 1024];
        loop {
            if !active() {
                return Err(invalid());
            }
            let count = reader.read(&mut buffer).map_err(|_| invalid())?;
            if count == 0 {
                break;
            }
            copied = copied.checked_add(count as u64).ok_or_else(invalid)?;
            if copied > size {
                return Err(invalid());
            }
            hash.update(&buffer[..count]);
            output.write_all(&buffer[..count]).map_err(|_| invalid())?;
        }
        if !active() {
            return Err(invalid());
        }
        output.sync_all().map_err(|_| invalid())?;
        if !active() {
            return Err(invalid());
        }
        let sha256: String = hash
            .finish()
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        if copied != size || sha256 != reference.sha256 {
            return Err(invalid());
        }
        let final_info = self.root.stat_at("input").map_err(|_| invalid())?.info;
        if final_info.identity != info.identity
            || final_info.size != size
            || final_info.nlink != 1
            || final_info.kind != FileKind::Regular
        {
            return Err(invalid());
        }
        self.root
            .sync_dir(SyncMode::StandardFsync)
            .map_err(|_| invalid())?;
        Ok(InputPin {
            identity: info.identity,
            size,
            sha256,
        })
    }
}

impl Drop for BatchStage {
    fn drop(&mut self) {
        if let Some(identity) = self.input_identity
            && self.root.stat_at("input").is_ok_and(|s| {
                s.info.identity == identity && s.info.kind == FileKind::Regular && s.info.nlink == 1
            })
        {
            let _ = self.root.unlink_at("input");
        }
        if let Some(identity) = self.work_identity {
            let _ = self.root.remove_private_empty_dir_at("work", identity);
        }
        let _ = self
            .parent
            .remove_private_empty_dir_at(&self.name, self.identity);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn copies_verified_bytes_and_removes_stage() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().canonicalize().unwrap();
        std::fs::write(path.join("source"), b"synthetic input").unwrap();
        let root = Arc::new(Root::open(&path, true, None).unwrap());
        let sha256: String = ring::digest::digest(&SHA256, b"synthetic input")
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        let mut reference = MediaArtifactReference {
            file_path: path.join("source"),
            mime_type: String::new(),
            byte_length: 15,
            sha256: sha256.clone(),
            format: String::new(),
            role: String::new(),
            fingerprint: String::new(),
        };
        {
            let mut stage = BatchStage::create(root.clone()).unwrap();
            let pin = stage.copy_input(&root, &path, &reference, 100).unwrap();
            assert_eq!(pin.size, 15);
            assert_eq!(pin.sha256, sha256);
            use std::io::{Read, Seek, SeekFrom, Write};
            let mut first = std::fs::File::from(stage.child_input_fd(&pin).unwrap());
            let mut second = std::fs::File::from(stage.child_input_fd(&pin).unwrap());
            first.seek(SeekFrom::Start(5)).unwrap();
            let mut byte = [0];
            second.read_exact(&mut byte).unwrap();
            assert_eq!(byte[0], b's');
            assert!(first.write_all(b"x").is_err());
            assert_eq!(
                stage
                    .root
                    .read_file_at_identity("input", 100, pin.identity)
                    .unwrap(),
                b"synthetic input"
            );
        }
        assert_eq!(root.names_at("").unwrap(), vec!["source"]);
        {
            let mut stage = BatchStage::create(root.clone()).unwrap();
            assert!(stage.copy_input(&root, &path, &reference, 14).is_err());
        }
        assert_eq!(root.names_at("").unwrap(), vec!["source"]);
        {
            let mut stage = BatchStage::create(root.clone()).unwrap();
            let mut checks = 0;
            assert!(
                stage
                    .copy_input_checked(&root, &path, &reference, 100, || {
                        checks += 1;
                        checks < 3
                    })
                    .is_err()
            );
        }
        assert_eq!(root.names_at("").unwrap(), vec!["source"]);
        reference.sha256 = "0".repeat(64);
        {
            let mut stage = BatchStage::create(root.clone()).unwrap();
            assert!(stage.copy_input(&root, &path, &reference, 100).is_err());
        }
        assert_eq!(root.names_at("").unwrap(), vec!["source"]);
    }
}
