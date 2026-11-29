use noko_fsafe::{FileKind, FsafeError, Root};
use std::{
    collections::BTreeSet,
    path::{Component, Path},
};

/// Derive the complete set of parent directories of relative file paths.
pub fn canonical_directories(files: &[String]) -> Result<BTreeSet<String>, FsafeError> {
    let mut dirs = BTreeSet::new();
    for file in files {
        let path = Path::new(file);
        if path.as_os_str().is_empty()
            || !path.components().all(|c| matches!(c, Component::Normal(_)))
        {
            return Err(FsafeError::InvalidPath);
        }
        let mut parent = path.parent();
        while let Some(path) = parent {
            if path.as_os_str().is_empty() {
                break;
            }
            dirs.insert(path.to_str().ok_or(FsafeError::InvalidPath)?.to_owned());
            parent = path.parent();
        }
    }
    Ok(dirs)
}

/// Verify exact directory and file membership, rejecting links and special entries.
pub fn validate_topology(
    root: &Root,
    expected_files: &BTreeSet<String>,
    expected_dirs: &BTreeSet<String>,
) -> Result<(), FsafeError> {
    fn visit(
        root: &Root,
        prefix: &str,
        files: &mut BTreeSet<String>,
        dirs: &mut BTreeSet<String>,
    ) -> Result<(), FsafeError> {
        for name in root.names_at("")? {
            let path = if prefix.is_empty() {
                name.clone()
            } else {
                format!("{prefix}/{name}")
            };
            let info = root.stat_at(&name)?.info;
            match info.kind {
                FileKind::Regular => {
                    files.insert(path);
                }
                FileKind::Directory => {
                    let child = root.open_dir(&name)?;
                    if child.identity() != info.identity {
                        return Err(FsafeError::IdentityChanged);
                    }
                    dirs.insert(path.clone());
                    visit(&child, &path, files, dirs)?;
                }
                FileKind::Symlink => return Err(FsafeError::Symlink),
                FileKind::Special => return Err(FsafeError::SpecialFile),
            }
        }
        Ok(())
    }
    let mut files = BTreeSet::new();
    let mut dirs = BTreeSet::new();
    visit(root, "", &mut files, &mut dirs)?;
    if &files != expected_files || &dirs != expected_dirs {
        return Err(FsafeError::InvalidPath);
    }
    Ok(())
}
