use std::{
    cell::RefCell,
    fs, io,
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
};
static NEXT: AtomicU64 = AtomicU64::new(0);

/// Private, automatically removed directory tree for a single case.
#[derive(Debug)]
pub struct IsolatedHome {
    root: PathBuf,
    keep: bool,
    trusted_fixture: RefCell<Option<PathBuf>>,
}
impl IsolatedHome {
    /// Create the isolation tree.
    pub fn new(keep: bool) -> io::Result<Self> {
        // macOS TMPDIR can make nested Unix-domain socket paths exceed their limit.
        #[cfg(unix)]
        let root = PathBuf::from("/tmp");
        #[cfg(not(unix))]
        let root = std::env::temp_dir();
        Self::new_in(root, keep)
    }

    /// Create an isolated home under the checkout for native custody fixtures.
    #[cfg(target_os = "macos")]
    pub(crate) fn new_trusted(keep: bool) -> io::Result<Self> {
        let target = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../target")
            .canonicalize()?;
        Self::new_in(target, keep)
    }

    fn new_in(mut root: PathBuf, keep: bool) -> io::Result<Self> {
        loop {
            let n = NEXT.fetch_add(1, Ordering::Relaxed);
            root.push(format!("noko-parity-{}-{n}", std::process::id()));
            let mut builder = fs::DirBuilder::new();
            #[cfg(unix)]
            {
                use std::os::unix::fs::DirBuilderExt;
                builder.mode(0o700);
            }
            match builder.create(&root) {
                Ok(()) => break,
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
                    root.pop();
                }
                Err(e) => return Err(e),
            }
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&root, fs::Permissions::from_mode(0o700))?;
        }
        let root = fs::canonicalize(root)?;
        let home = Self {
            root,
            keep,
            trusted_fixture: RefCell::new(None),
        };
        for dir in ["home", "project", "tmp", "bin", "mocks", "logs"] {
            fs::create_dir(home.root.join(dir))?;
        }
        Ok(home)
    }
    /// Create a private case-owned directory below the checkout's trusted target path.
    #[cfg(target_os = "macos")]
    pub(crate) fn trusted_fixture_dir(&self) -> io::Result<PathBuf> {
        let target = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../target")
            .canonicalize()?;
        loop {
            let n = NEXT.fetch_add(1, Ordering::Relaxed);
            let path = target.join(format!("parity-native-{}-{n}", std::process::id()));
            let mut builder = fs::DirBuilder::new();
            #[cfg(unix)]
            {
                use std::os::unix::fs::DirBuilderExt;
                builder.mode(0o700);
            }
            match builder.create(&path) {
                Ok(()) => {
                    *self.trusted_fixture.borrow_mut() = Some(path.clone());
                    return Ok(path);
                }
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e),
            }
        }
    }
    /// Root of the isolation tree.
    pub fn root(&self) -> &Path {
        &self.root
    }
    /// Path below the isolation tree.
    pub fn path(&self, name: &str) -> PathBuf {
        self.root.join(name)
    }
}
impl Drop for IsolatedHome {
    fn drop(&mut self) {
        if !self.keep {
            let _ = fs::remove_dir_all(&self.root);
            if let Some(path) = self.trusted_fixture.get_mut().take() {
                let _ = fs::remove_dir_all(path);
            }
        }
    }
}
