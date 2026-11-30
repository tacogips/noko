//! Exact no-follow observations of file and tree targets for transaction replay.

use crate::archive::{MAX_ENTRIES, MAX_ENTRY_BYTES, MAX_EXPANDED_BYTES};
#[cfg(unix)]
use crate::checked_file::CheckedFile;
use noko_fsafe::{FileKind, FsafeError, Root, StatInfo};
use ring::digest::{Context, SHA256};
use std::{fmt::Write as _, io};

const TREE_DOMAIN: &[u8] = b"noko-pkg-txn-tree-v1\0";
const MAX_PATH_BYTES: usize = 4096;
const MAX_DEPTH: usize = 128;
const MAX_INVENTORY_PATH_BYTES: usize = 64 * 1024 * 1024;

#[derive(Debug, thiserror::Error)]
pub(crate) enum TargetDigestError {
    #[error("transaction target exceeds digest limits")]
    LimitExceeded,
    #[error("transaction target filesystem: {0}")]
    Filesystem(#[from] FsafeError),
    #[error("transaction target read: {0}")]
    Io(#[from] io::Error),
}

struct Located<'a> {
    parent: Root,
    leaf: &'a str,
    stat: StatInfo,
}

/// Observe an exact relative target without interpreting any package manifests.
///
/// Regular file digests are SHA-256 of their bytes. Tree digests frame each
/// entry's type, exact relative spelling, owner, permissions and content.
/// Callers separately establish which file type a target is authorized to use.
pub(crate) fn observe_target(
    scope: &Root,
    relative: &str,
) -> Result<Option<String>, TargetDigestError> {
    observe(scope, relative, None)
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct OwnedTree {
    pub(crate) digest: String,
    pub(crate) files: Vec<String>,
}

/// Observe a tree and bind its entire payload to its original inodes.
pub(crate) fn observe_owned_tree(
    scope: &Root,
    relative: &str,
) -> Result<Option<OwnedTree>, TargetDigestError> {
    let mut files = Vec::new();
    Ok(observe(scope, relative, Some(&mut files))?.map(|digest| OwnedTree { digest, files }))
}

fn observe(
    scope: &Root,
    relative: &str,
    owned_files: Option<&mut Vec<String>>,
) -> Result<Option<String>, TargetDigestError> {
    if !noko_fsafe::valid_rel(relative) {
        return Err(FsafeError::InvalidPath.into());
    }
    if relative.len() > MAX_PATH_BYTES || relative.split('/').count() > MAX_DEPTH {
        return Err(TargetDigestError::LimitExceeded);
    }
    scope.require_identity()?;
    let Some(located) = locate(scope, relative)? else {
        if locate(scope, relative)?.is_some() {
            return Err(FsafeError::IdentityChanged.into());
        }
        return Ok(None);
    };

    let mut hash = Context::new(&SHA256);
    match checked_kind(located.stat)? {
        FileKind::Regular if owned_files.is_none() => {
            if located.stat.info.size > MAX_ENTRY_BYTES {
                return Err(TargetDigestError::LimitExceeded);
            }
            hash_file(&located.parent, located.leaf, located.stat, &mut hash)?;
        }
        FileKind::Directory => hash_tree(&located, &mut hash, owned_files)?,
        FileKind::Regular => return Err(FsafeError::NotDirectory.into()),
        _ => return Err(FsafeError::Unsupported.into()),
    }
    let repeated = locate(scope, relative)?.ok_or(FsafeError::IdentityChanged)?;
    if repeated.stat != located.stat || repeated.parent.identity() != located.parent.identity() {
        return Err(FsafeError::IdentityChanged.into());
    }
    let mut digest = String::from("sha256:");
    for byte in hash.finish().as_ref() {
        write!(&mut digest, "{byte:02x}").expect("writing to a String cannot fail");
    }
    Ok(Some(digest))
}

fn locate<'a>(scope: &Root, relative: &'a str) -> Result<Option<Located<'a>>, TargetDigestError> {
    let mut parent = scope.open_dir("")?;
    let device = scope.identity().dev;
    let mut parts = relative.split('/').peekable();
    while let Some(leaf) = parts.next() {
        let Some(stat) = exact_child(&parent, leaf)? else {
            return Ok(None);
        };
        if stat.info.identity.dev != device {
            return Err(FsafeError::IdentityChanged.into());
        }
        let kind = checked_kind(stat)?;
        if parts.peek().is_none() {
            return Ok(Some(Located { parent, leaf, stat }));
        }
        if kind != FileKind::Directory {
            return Err(FsafeError::NotDirectory.into());
        }
        let directory = parent.open_dir(leaf)?;
        if directory.stat_at("")? != stat {
            return Err(FsafeError::IdentityChanged.into());
        }
        parent = directory;
    }
    Err(FsafeError::InvalidPath.into())
}

fn exact_child(parent: &Root, leaf: &str) -> Result<Option<StatInfo>, TargetDigestError> {
    let spelled = parent
        .names_at("")?
        .binary_search_by(|name| name.as_str().cmp(leaf))
        .is_ok();
    match parent.stat_at(leaf) {
        Ok(stat) if spelled => Ok(Some(stat)),
        Err(FsafeError::Io { source, .. })
            if !spelled && source.kind() == io::ErrorKind::NotFound =>
        {
            Ok(None)
        }
        // An alias that resolves on a case-insensitive or normalization-sensitive
        // volume must never count as absent or as the requested literal target.
        Ok(_) => Err(FsafeError::IdentityChanged.into()),
        Err(error) => Err(error.into()),
    }
}

fn checked_kind(stat: StatInfo) -> Result<FileKind, FsafeError> {
    match stat.info.kind {
        FileKind::Regular if stat.info.nlink != 1 => Err(FsafeError::HardLinked),
        FileKind::Symlink => Err(FsafeError::Symlink),
        FileKind::Special => Err(FsafeError::SpecialFile),
        kind => Ok(kind),
    }
}

#[derive(Debug, PartialEq, Eq)]
struct TreeEntry {
    raw: String,
    stat: StatInfo,
}

#[derive(Default)]
struct Inventory {
    entries: Vec<TreeEntry>,
    file_bytes: u64,
    path_bytes: usize,
}

fn inventory(root: &Root, expected: StatInfo) -> Result<Vec<TreeEntry>, TargetDigestError> {
    let mut found = Inventory::default();
    if root.stat_at("")? != expected {
        return Err(FsafeError::IdentityChanged.into());
    }
    walk(root, "", 0, expected, &mut found)?;
    found
        .entries
        .sort_unstable_by(|left, right| left.raw.cmp(&right.raw));
    Ok(found.entries)
}

fn walk(
    root: &Root,
    prefix: &str,
    depth: usize,
    expected: StatInfo,
    inventory: &mut Inventory,
) -> Result<(), TargetDigestError> {
    let children = root.names_at("")?;
    if children.len() > MAX_ENTRIES - inventory.entries.len() {
        return Err(TargetDigestError::LimitExceeded);
    }
    for leaf in children {
        let raw = if prefix.is_empty() {
            leaf.clone()
        } else {
            format!("{prefix}/{leaf}")
        };
        inventory.path_bytes = inventory
            .path_bytes
            .checked_add(raw.len())
            .ok_or(TargetDigestError::LimitExceeded)?;
        if depth == MAX_DEPTH
            || raw.len() > MAX_PATH_BYTES
            || inventory.path_bytes > MAX_INVENTORY_PATH_BYTES
            || inventory.entries.len() == MAX_ENTRIES
        {
            return Err(TargetDigestError::LimitExceeded);
        }
        let stat = root.stat_at(&leaf)?;
        if stat.info.identity.dev != expected.info.identity.dev {
            return Err(FsafeError::IdentityChanged.into());
        }
        let kind = checked_kind(stat)?;
        if kind == FileKind::Regular {
            inventory.file_bytes = inventory
                .file_bytes
                .checked_add(stat.info.size)
                .ok_or(TargetDigestError::LimitExceeded)?;
            if stat.info.size > MAX_ENTRY_BYTES || inventory.file_bytes > MAX_EXPANDED_BYTES {
                return Err(TargetDigestError::LimitExceeded);
            }
        }
        inventory.entries.push(TreeEntry {
            raw: raw.clone(),
            stat,
        });
        if kind == FileKind::Directory {
            let child = root.open_dir(&leaf)?;
            if child.stat_at("")? != stat {
                return Err(FsafeError::IdentityChanged.into());
            }
            walk(&child, &raw, depth + 1, stat, inventory)?;
            if root.stat_at(&leaf)? != stat {
                return Err(FsafeError::IdentityChanged.into());
            }
        }
    }
    if root.stat_at("")? != expected {
        return Err(FsafeError::IdentityChanged.into());
    }
    Ok(())
}

fn hash_tree(
    located: &Located<'_>,
    hash: &mut Context,
    mut owned_files: Option<&mut Vec<String>>,
) -> Result<(), TargetDigestError> {
    let root = located.parent.open_dir(located.leaf)?;
    let first = inventory(&root, located.stat)?;
    hash.update(TREE_DOMAIN);
    if owned_files.is_some() {
        hash.update(b"owned\0");
        update_identity(hash, located.stat);
    }
    update_mode_and_owner(hash, located.stat);
    hash.update(&(first.len() as u64).to_be_bytes());
    for entry in &first {
        match entry.stat.info.kind {
            FileKind::Directory => hash.update(b"d"),
            FileKind::Regular => hash.update(b"f"),
            _ => return Err(FsafeError::Unsupported.into()),
        }
        hash.update(&(entry.raw.len() as u64).to_be_bytes());
        hash.update(entry.raw.as_bytes());
        update_mode_and_owner(hash, entry.stat);
        if let Some(files) = owned_files.as_deref_mut() {
            update_identity(hash, entry.stat);
            if entry.stat.info.kind == FileKind::Regular {
                files.push(entry.raw.clone());
            }
        }
        if entry.stat.info.kind == FileKind::Regular {
            hash.update(&entry.stat.info.size.to_be_bytes());
            let (prefix, leaf) = noko_fsafe::split_leaf(&entry.raw)?;
            hash_file(&root.open_dir(&prefix)?, &leaf, entry.stat, hash)?;
        }
    }
    if inventory(&root, located.stat)? != first {
        return Err(FsafeError::IdentityChanged.into());
    }
    Ok(())
}

fn update_identity(hash: &mut Context, stat: StatInfo) {
    hash.update(&stat.info.identity.dev.to_be_bytes());
    hash.update(&stat.info.identity.ino.to_be_bytes());
}

fn update_mode_and_owner(hash: &mut Context, stat: StatInfo) {
    hash.update(&(stat.info.mode & 0o7777).to_be_bytes());
    hash.update(&stat.info.uid.to_be_bytes());
}

#[cfg(unix)]
fn hash_file(
    parent: &Root,
    leaf: &str,
    stat: StatInfo,
    hash: &mut Context,
) -> Result<(), TargetDigestError> {
    use std::io::Read;
    let mut checked = CheckedFile::open(parent, leaf, stat)?;
    let mut remaining = checked.size();
    let mut chunk = [0; 32 * 1024];
    while remaining != 0 {
        let count = remaining.min(chunk.len() as u64) as usize;
        checked.file.read_exact(&mut chunk[..count])?;
        hash.update(&chunk[..count]);
        remaining -= count as u64;
    }
    checked.verify(parent, leaf)?;
    Ok(())
}

#[cfg(not(unix))]
fn hash_file(_: &Root, _: &str, _: StatInfo, _: &mut Context) -> Result<(), TargetDigestError> {
    Err(FsafeError::Unsupported.into())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::{
        fs,
        os::unix::{
            fs::{PermissionsExt, symlink},
            net::UnixListener,
        },
        path::{Path, PathBuf},
    };

    fn fixture() -> (tempfile::TempDir, PathBuf, Root) {
        let temporary = tempfile::tempdir().unwrap();
        let path = temporary.path().canonicalize().unwrap();
        let root = Root::open(&path, true, None).unwrap();
        (temporary, path, root)
    }

    #[test]
    fn observes_only_genuine_absence_and_hashes_exact_standalone_file_bytes() {
        let (_temporary, path, root) = fixture();
        assert_eq!(observe_target(&root, "missing/receipt.json").unwrap(), None);
        assert!(observe_target(&root, "../receipt.json").is_err());
        fs::create_dir(path.join("receipts")).unwrap();
        let receipt = path.join("receipts/fixture.json");
        fs::write(&receipt, b"abc").unwrap();
        assert_eq!(
            observe_target(&root, "receipts/fixture.json")
                .unwrap()
                .as_deref(),
            Some("sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        );
        assert!(observe_target(&root, "receipts/fixture.json/nested").is_err());
        let alias = path.join("receipts/Fixture.json");
        if alias.exists() {
            assert!(matches!(
                observe_target(&root, "receipts/Fixture.json"),
                Err(TargetDigestError::Filesystem(FsafeError::IdentityChanged))
            ));
        } else {
            assert_eq!(
                observe_target(&root, "receipts/Fixture.json").unwrap(),
                None
            );
        }
        fs::remove_file(receipt).unwrap();
        assert_eq!(
            observe_target(&root, "receipts/fixture.json").unwrap(),
            None
        );
    }

    #[test]
    fn tree_digest_binds_bytes_modes_spelling_and_empty_directories_without_manifest() {
        let (_temporary, path, root) = fixture();
        let tree = path.join("tree");
        fs::create_dir(&tree).unwrap();
        fs::create_dir(tree.join("empty")).unwrap();
        let file = tree.join("workflow.json");
        fs::write(&file, b"not a manifest").unwrap();
        let original = observe_target(&root, "tree").unwrap().unwrap();

        fs::rename(&tree, path.join("moved")).unwrap();
        assert_eq!(observe_target(&root, "tree").unwrap(), None);
        assert_eq!(
            observe_target(&root, "moved").unwrap().as_deref(),
            Some(original.as_str())
        );
        let tree = path.join("moved");
        let file = tree.join("workflow.json");
        fs::write(&file, b"new bad fixtur").unwrap(); // Same length.
        assert_ne!(observe_target(&root, "moved").unwrap().unwrap(), original);
        fs::write(&file, b"not a manifest").unwrap();
        let mode = fs::metadata(&file).unwrap().permissions().mode();
        fs::set_permissions(&file, fs::Permissions::from_mode(mode | 0o100)).unwrap();
        assert_ne!(observe_target(&root, "moved").unwrap().unwrap(), original);
        fs::set_permissions(&file, fs::Permissions::from_mode(mode)).unwrap();

        fs::rename(&file, tree.join("intermediate")).unwrap();
        let renamed = tree.join("Workflow.json");
        fs::rename(tree.join("intermediate"), &renamed).unwrap();
        assert_ne!(observe_target(&root, "moved").unwrap().unwrap(), original);
        fs::rename(&renamed, tree.join("intermediate")).unwrap();
        fs::rename(tree.join("intermediate"), &file).unwrap();

        fs::remove_dir(tree.join("empty")).unwrap();
        assert_ne!(observe_target(&root, "moved").unwrap().unwrap(), original);
        fs::create_dir(tree.join("empty")).unwrap();
        assert_eq!(observe_target(&root, "moved").unwrap().unwrap(), original);
    }

    #[test]
    fn rejects_symlinks_hard_links_special_entries_and_oversized_leaves() {
        let (_temporary, path, root) = fixture();
        fs::create_dir(path.join("tree")).unwrap();
        fs::write(path.join("source"), b"inert").unwrap();
        symlink(Path::new("source"), path.join("alias")).unwrap();
        symlink(Path::new("../source"), path.join("tree/link")).unwrap();
        for name in ["alias", "alias/nested", "tree"] {
            assert!(matches!(
                observe_target(&root, name),
                Err(TargetDigestError::Filesystem(FsafeError::Symlink))
            ));
        }
        fs::remove_file(path.join("tree/link")).unwrap();

        fs::hard_link(path.join("source"), path.join("tree/hard")).unwrap();
        for name in ["source", "tree"] {
            assert!(matches!(
                observe_target(&root, name),
                Err(TargetDigestError::Filesystem(FsafeError::HardLinked))
            ));
        }
        fs::remove_file(path.join("tree/hard")).unwrap();

        let socket = path.join("tree/socket");
        let _listener = UnixListener::bind(&socket).unwrap();
        assert!(matches!(
            observe_target(&root, "tree"),
            Err(TargetDigestError::Filesystem(FsafeError::SpecialFile))
        ));
        fs::remove_file(socket).unwrap();

        let oversized = fs::File::create(path.join("tree/big")).unwrap();
        oversized.set_len(MAX_ENTRY_BYTES + 1).unwrap();
        for name in ["tree/big", "tree"] {
            assert!(matches!(
                observe_target(&root, name),
                Err(TargetDigestError::LimitExceeded)
            ));
        }
    }
}
