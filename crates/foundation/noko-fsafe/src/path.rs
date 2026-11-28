use crate::{FileInfo, FileKind, FsafeError, OwnerCheck};

/// Validate one lexical path component.
#[must_use]
pub fn valid_component(c: &[u8]) -> bool {
    !c.is_empty() && c != b"." && c != b".." && !c.contains(&b'/') && !c.contains(&0)
}
/// Validate a nonempty relative path without dot components.
#[must_use]
pub fn valid_rel(p: &str) -> bool {
    !p.is_empty() && !p.starts_with('/') && p.split('/').all(|c| valid_component(c.as_bytes()))
}
/// Split a relative path; the empty path identifies the root itself.
pub fn split_rel(p: &str) -> Result<Vec<String>, FsafeError> {
    if p.is_empty() {
        Ok(Vec::new())
    } else if valid_rel(p) {
        Ok(p.split('/').map(str::to_owned).collect())
    } else {
        Err(FsafeError::InvalidPath)
    }
}
/// Split a valid relative path into parent and leaf.
pub fn split_leaf(p: &str) -> Result<(String, String), FsafeError> {
    if !valid_rel(p) {
        return Err(FsafeError::InvalidPath);
    }
    let (parent, leaf) = p.rsplit_once('/').unwrap_or(("", p));
    Ok((parent.to_owned(), leaf.to_owned()))
}
/// Determine whether a lexical component is the parent marker.
#[must_use]
pub fn has_parent_component(p: &str) -> bool {
    p.split('/').any(|c| c == "..")
}
/// Strip a literal root path at a component boundary.
#[must_use]
pub fn trim_root(path: &str, root: &str) -> Option<String> {
    if path == root {
        return Some(String::new());
    }
    let prefix = if root.ends_with('/') {
        root.to_owned()
    } else {
        format!("{root}/")
    };
    path.strip_prefix(&prefix).map(str::to_owned)
}
/// Clean a path lexically, without accessing the filesystem.
#[must_use]
pub fn clean_lexical(path: &str) -> String {
    let rooted = path.starts_with('/');
    let mut parts = Vec::new();
    for c in path.split('/') {
        match c {
            "" | "." => (),
            ".." => match parts.last() {
                Some(&last) if last != ".." => {
                    parts.pop();
                }
                _ if !rooted => parts.push(".."),
                _ => (),
            },
            _ => parts.push(c),
        }
    }
    let joined = parts.join("/");
    if rooted {
        format!("/{joined}")
    } else if joined.is_empty() {
        ".".to_owned()
    } else {
        joined
    }
}
/// Enforce kind, ownership, permissions and link policy in that order.
pub fn check_owner_policy(
    meta: &FileInfo,
    check: &OwnerCheck,
    euid: u32,
) -> Result<(), FsafeError> {
    if meta.kind == FileKind::Symlink {
        return Err(FsafeError::Symlink);
    }
    let expected = if check.want_dir {
        FileKind::Directory
    } else {
        FileKind::Regular
    };
    if meta.kind != expected {
        return Err(if meta.kind == FileKind::Special {
            FsafeError::SpecialFile
        } else if check.want_dir {
            FsafeError::NotDirectory
        } else {
            FsafeError::NotRegular
        });
    }
    if meta.uid != euid {
        return Err(FsafeError::NotOwner);
    }
    if match check.allowed_perm {
        None => meta.mode & 0o077 != 0,
        Some(perm) => meta.mode & 0o777 != perm & 0o777,
    } {
        return Err(FsafeError::PermissiveMode);
    }
    if !check.want_dir && check.require_single_link && meta.nlink > 1 {
        return Err(FsafeError::HardLinked);
    }
    Ok(())
}
