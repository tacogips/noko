use std::{
    collections::BTreeMap,
    fs, io,
    path::{Path, PathBuf},
    time::SystemTime,
};

/// Snapshot of names and modification times in the real product state trees.
#[derive(Debug, PartialEq, Eq)]
pub struct HomeCanary {
    entries: BTreeMap<PathBuf, Option<SystemTime>>,
    home: PathBuf,
}
impl HomeCanary {
    /// Capture a real home directory, without modifying it.
    pub fn capture(home: &Path) -> io::Result<Self> {
        let mut entries = BTreeMap::new();
        for name in [".riela", ".noko"] {
            visit(&home.join(name), &mut entries)?;
        }
        Ok(Self {
            entries,
            home: home.to_path_buf(),
        })
    }
    /// Detect any changes since capture.
    pub fn unchanged(&self) -> io::Result<bool> {
        Ok(*self == Self::capture(&self.home)?)
    }
}
fn visit(path: &Path, entries: &mut BTreeMap<PathBuf, Option<SystemTime>>) -> io::Result<()> {
    let meta = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e),
    };
    entries.insert(path.to_path_buf(), meta.modified().ok());
    if meta.is_dir() {
        for child in fs::read_dir(path)? {
            visit(&child?.path(), entries)?;
        }
    }
    Ok(())
}
