//! Deterministic tree comparisons for captured registry recovery states.
use std::{collections::BTreeMap, fs, path::Path};

/// One filesystem entry included in a recovery comparison.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TreeEntry {
    /// The Unix permission and special bits.
    pub mode: u32,
    /// File content digest, or `None` for a directory.
    pub sha256: Option<String>,
}

/// Digest each path, mode and file content without following symbolic links.
#[cfg(unix)]
pub fn tree_digest(root: &Path) -> Result<BTreeMap<String, TreeEntry>, String> {
    use std::{fmt::Write, os::unix::fs::PermissionsExt};
    fn walk(
        base: &Path,
        path: &Path,
        entries: &mut BTreeMap<String, TreeEntry>,
    ) -> Result<(), String> {
        let metadata = fs::symlink_metadata(path).map_err(|e| e.to_string())?;
        let relative = path.strip_prefix(base).map_err(|e| e.to_string())?;
        let name = if relative.as_os_str().is_empty() {
            "."
        } else {
            relative.to_str().ok_or("non-UTF-8 path")?
        };
        let sha256 = if metadata.is_file() {
            let bytes = fs::read(path).map_err(|e| e.to_string())?;
            let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
            let mut hex = String::with_capacity(64);
            for byte in digest.as_ref() {
                write!(&mut hex, "{byte:02x}").map_err(|e| e.to_string())?;
            }
            Some(hex)
        } else if metadata.is_dir() {
            None
        } else {
            return Err(format!("unsupported file type: {name}"));
        };
        entries.insert(
            name.to_owned(),
            TreeEntry {
                mode: metadata.permissions().mode() & 0o7777,
                sha256,
            },
        );
        if metadata.is_dir() {
            for entry in fs::read_dir(path).map_err(|e| e.to_string())? {
                walk(base, &entry.map_err(|e| e.to_string())?.path(), entries)?;
            }
        }
        Ok(())
    }
    let mut entries = BTreeMap::new();
    walk(root, root, &mut entries)?;
    Ok(entries)
}
