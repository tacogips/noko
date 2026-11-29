use noko_fsafe::{Container, FsafeError, Root, realpath_longest_prefix};
use serde::{Serialize, de::DeserializeOwned};
use std::{fmt::Write, path::Path};

/// Owner-only temporary snapshot container. It is preserved unless explicitly closed.
pub struct Detached {
    container: Container,
    root: Root,
    preserve: bool,
}

impl Detached {
    /// Create a new snapshot container beneath a resolved temporary directory.
    pub fn create(tmp: &Path) -> Result<Self, FsafeError> {
        let tmp = realpath_longest_prefix(tmp)?;
        let container = Container::create(&tmp, "noko-temporary-snapshot-")?;
        container.root().mkdir_at("root", 0o700)?;
        let root = container.root().open_dir("root")?;
        Ok(Self {
            container,
            root,
            preserve: false,
        })
    }

    /// Open a current or legacy snapshot container with checked owner-only permissions.
    pub fn open(path: &Path) -> Result<Self, FsafeError> {
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or(FsafeError::InvalidPath)?;
        let prefix = if name.starts_with("noko-temporary-snapshot-") {
            "noko-temporary-snapshot-"
        } else {
            "riela-temporary-snapshot-"
        };
        let container = Container::open(path, prefix)?;
        let root = container.root().open_dir("root")?;
        let info = root.stat_at("")?.info;
        if info.uid != noko_fsafe::current_euid() {
            return Err(FsafeError::NotOwner);
        }
        if info.mode & 0o077 != 0 {
            return Err(FsafeError::PermissiveMode);
        }
        Ok(Self {
            container,
            root,
            preserve: false,
        })
    }

    /// Access the snapshot root.
    #[must_use]
    pub fn root(&self) -> &Root {
        &self.root
    }

    /// Path of the owner-only container.
    #[must_use]
    pub fn path(&self) -> &Path {
        self.container.path()
    }

    /// Preserve the container after interruption.
    pub fn preserve(&mut self) {
        self.preserve = true;
    }

    /// Persist a canonical JSON record and its SHA-256 sidecar.
    pub fn write_record<T: Serialize>(&self, name: &str, value: &T) -> Result<(), FsafeError> {
        self.container.require_identity()?;
        let value = serde_json::to_value(value).map_err(|_| FsafeError::InvalidPath)?;
        let bytes = serde_json::to_vec(&value).map_err(|_| FsafeError::InvalidPath)?;
        let sidecar = digest(&bytes);
        self.root.write_atomic(name, &bytes, 0o600)?;
        self.root
            .write_atomic(&format!("{name}.sha256"), sidecar.as_bytes(), 0o600)
    }

    /// Read and authenticate a canonical JSON record and its sidecar.
    pub fn read_record<T: DeserializeOwned>(
        &self,
        name: &str,
        max_bytes: u64,
    ) -> Result<T, FsafeError> {
        self.container.require_identity()?;
        let bytes = self.root.read_file(name, max_bytes)?;
        let sidecar = self.root.read_file(&format!("{name}.sha256"), 65)?;
        if sidecar != digest(&bytes).as_bytes() {
            return Err(FsafeError::InvalidPath);
        }
        let json: serde_json::Value =
            serde_json::from_slice(&bytes).map_err(|_| FsafeError::InvalidPath)?;
        if serde_json::to_vec(&json).map_err(|_| FsafeError::InvalidPath)? != bytes {
            return Err(FsafeError::InvalidPath);
        }
        serde_json::from_value(json).map_err(|_| FsafeError::InvalidPath)
    }

    /// Remove an unpreserved container only when no transaction marker exists.
    pub fn close(self) -> Result<(), FsafeError> {
        if self.preserve {
            return Ok(());
        }
        let entries = self.root.names_at("")?;
        if entries.iter().any(|name| {
            name == "active.json"
                || name == "active.json.sha256"
                || name == ".noko-transaction"
                || name == ".riela-transaction"
        }) {
            return Ok(());
        }
        self.container.destroy()
    }
}

fn digest(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(65);
    for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
        let _ = write!(out, "{byte:02x}");
    }
    out.push('\n');
    out
}
