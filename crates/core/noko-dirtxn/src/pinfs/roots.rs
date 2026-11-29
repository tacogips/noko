use noko_fsafe::{FaultHooks, FsafeError, Root, realpath_longest_prefix};
use std::{
    path::{Component, Path, PathBuf},
    sync::Arc,
};

/// Directory descriptor paired with its configured path for replacement detection.
pub struct PinnedRoot {
    root: Root,
    configured: PathBuf,
    input: PathBuf,
}

impl PinnedRoot {
    /// Open an existing base then walk relative components without following links.
    pub fn open_anchored(
        base: &Path,
        components: &Path,
        create: bool,
        hooks: Option<Arc<dyn FaultHooks>>,
    ) -> Result<Self, FsafeError> {
        let input = base.join(components);
        let base = realpath_longest_prefix(base)?;
        let mut root = Root::open(&base, true, hooks)?;
        let mut configured = base;
        for component in components.components() {
            let Component::Normal(name) = component else {
                return Err(FsafeError::InvalidPath);
            };
            let name = name.to_str().ok_or(FsafeError::InvalidPath)?;
            if create {
                match root.mkdir_at(name, 0o700) {
                    Ok(()) | Err(FsafeError::AlreadyExists) => (),
                    Err(FsafeError::Io { source, .. })
                        if source.kind() == std::io::ErrorKind::AlreadyExists => {}
                    Err(error) => return Err(error),
                }
            }
            root = root.open_dir(name)?;
            configured.push(name);
        }
        Ok(Self {
            root,
            configured,
            input,
        })
    }

    /// Resolve the existing prefix and walk the resulting absolute path from slash.
    pub fn open_from_slash(
        path: &Path,
        create: bool,
        hooks: Option<Arc<dyn FaultHooks>>,
    ) -> Result<Self, FsafeError> {
        let resolved = realpath_longest_prefix(path)?;
        let rel = resolved
            .strip_prefix("/")
            .map_err(|_| FsafeError::InvalidPath)?;
        Self::open_anchored(Path::new("/"), rel, create, hooks)
    }

    /// Access the pinned descriptor.
    #[must_use]
    pub fn root(&self) -> &Root {
        &self.root
    }

    /// Verify the configured name still refers to the pinned inode.
    pub fn require_configured_path_identity(&self) -> Result<(), FsafeError> {
        self.root.require_identity()?;
        let current = Root::open(&self.configured, true, None)?;
        if current.identity() != self.root.identity() {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }
}

/// Read a file lexically beneath the root without following links.
pub fn read_within(path: &Path, root: &PinnedRoot, max_bytes: u64) -> Result<Vec<u8>, FsafeError> {
    root.require_configured_path_identity()?;
    let rel = path
        .strip_prefix(&root.input)
        .map_err(|_| FsafeError::InvalidPath)?;
    if !rel.components().all(|c| matches!(c, Component::Normal(_))) {
        return Err(FsafeError::InvalidPath);
    }
    root.root
        .read_file(rel.to_str().ok_or(FsafeError::InvalidPath)?, max_bytes)
}
