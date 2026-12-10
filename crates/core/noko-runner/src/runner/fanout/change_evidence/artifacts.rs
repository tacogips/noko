//! Artifact manifests: identify artifact roots without copying them.

use std::collections::BTreeSet;
use std::io::Read;

use noko_fsafe::{FileKind, Identity, Root, StatInfo};
use ring::digest::{Context, SHA256};
use serde_json::{Map, Value, json};

use super::snapshot::{ErrorClass, Scanner, classify, hex, permissions, validate_path};
use super::{ARTIFACT_ENTRY_SCAN_LIMIT, SnapshotFailure};

const ROOT_UNREADABLE: &str = "fanout artifact root refuses unreadable entries";
const CHILD_UNREADABLE: &str = "fanout artifact root contains unreadable entries";

#[derive(Default)]
struct Counts {
    entries: usize,
    files: u64,
    directories: u64,
    symlinks: u64,
    other: u64,
    regular_file_bytes: u64,
}

impl Scanner<'_> {
    pub(super) fn artifact_manifests(
        &self,
        roots: &[String],
    ) -> Result<Map<String, Value>, SnapshotFailure> {
        let mut result = Map::new();
        for path in roots.iter().collect::<BTreeSet<_>>() {
            let manifest = self
                .artifact_manifest(path)
                .map_err(|f| f.annotated("artifact", path))?;
            result.insert(path.clone(), manifest);
        }
        Ok(result)
    }

    /// A regular file yields size and streaming SHA-256; a directory yields
    /// bounded counts and a membership digest. The root itself obeys path,
    /// symlink-ancestry and readability policy.
    fn artifact_manifest(&self, path: &str) -> Result<Value, SnapshotFailure> {
        validate_path(path)?;
        self.reject_symlink_components(path)?;
        let Some(initial) = self.status(path, true)? else {
            return Ok(json!({"kind": "missing"}));
        };
        match initial.info.kind {
            FileKind::Directory => {
                self.list_directory(path, ROOT_UNREADABLE)?;
                self.observe("artifact-directory", path);
                let manifest = self.directory_manifest(path, &initial)?;
                self.require_unchanged(path, &initial)?;
                Ok(manifest)
            }
            FileKind::Regular => {
                let digest = self.digest_file(path, &initial)?;
                self.observe("artifact-file", path);
                self.require_unchanged(path, &initial)?;
                Ok(json!({
                    "kind": "file",
                    "mode": permissions(&initial),
                    "size": initial.info.size,
                    "sha256": digest,
                }))
            }
            _ => Err(
                SnapshotFailure::policy("fanout artifact root refuses special entries").path(path),
            ),
        }
    }

    fn digest_file(&self, path: &str, initial: &StatInfo) -> Result<String, SnapshotFailure> {
        let mut reader = self.open_regular(path, initial, ROOT_UNREADABLE)?;
        let mut digest = Context::new(&SHA256);
        let mut buffer = vec![0; 1 << 16];
        let mut total = 0_u64;
        loop {
            let count = reader
                .read(&mut buffer)
                .map_err(|error| SnapshotFailure::filesystem(error, path))?;
            if count == 0 {
                break;
            }
            digest.update(&buffer[..count]);
            total += count as u64;
        }
        if total != initial.info.size {
            return Err(SnapshotFailure::mutation(path));
        }
        Ok(hex(digest.finish().as_ref()))
    }

    /// Depth-first scan in sorted order. Symlinks are counted, never followed.
    fn directory_manifest(&self, path: &str, initial: &StatInfo) -> Result<Value, SnapshotFailure> {
        let mut digest = Context::new(&SHA256);
        let mut counts = Counts::default();
        let mut truncated = false;
        let mut pending = vec![(path.to_owned(), initial.info.identity)];
        'scan: while let Some((current, expected)) = pending.pop() {
            let (directory, children) = self.artifact_children(&current, expected)?;
            let mut subdirectories = Vec::new();
            for child in children {
                if counts.entries >= ARTIFACT_ENTRY_SCAN_LIMIT {
                    truncated = true;
                    break 'scan;
                }
                let child_path = format!("{current}/{child}");
                let status = directory.stat_at(&child).map_err(|error| {
                    if classify(&error) == ErrorClass::Missing {
                        SnapshotFailure::mutation(&child_path)
                    } else {
                        SnapshotFailure::policy(CHILD_UNREADABLE).path(&child_path)
                    }
                })?;
                counts.entries += 1;
                let size = status.info.size;
                let marker = match status.info.kind {
                    FileKind::Directory => {
                        counts.directories += 1;
                        subdirectories.push((child_path.clone(), status.info.identity));
                        "d"
                    }
                    FileKind::Regular => {
                        counts.files += 1;
                        counts.regular_file_bytes = counts.regular_file_bytes.saturating_add(size);
                        "f"
                    }
                    FileKind::Symlink => {
                        counts.symlinks += 1;
                        "l"
                    }
                    FileKind::Special => {
                        counts.other += 1;
                        "s"
                    }
                };
                // Length-prefix the name: entry names may contain newlines, and
                // an unframed encoding would let two memberships collide.
                let relative = &child_path[path.len() + 1..];
                digest
                    .update(format!("{marker} {size} {}:{relative}\n", relative.len()).as_bytes());
            }
            pending.extend(subdirectories.into_iter().rev());
        }
        Ok(json!({
            "kind": "directory",
            "mode": permissions(initial),
            "entryCount": counts.entries,
            "regularFileBytes": counts.regular_file_bytes,
            "files": counts.files,
            "directories": counts.directories,
            "symlinks": counts.symlinks,
            "other": counts.other,
            "membershipSha256": hex(digest.finish().as_ref()),
            "scanTruncated": truncated,
            "scanLimit": ARTIFACT_ENTRY_SCAN_LIMIT,
        }))
    }

    /// List one directory inside an artifact root. It must still be the same
    /// non-symlink directory before and after listing, so a vanished or
    /// replaced directory is a retryable mutation, not a policy block.
    fn artifact_children(
        &self,
        current: &str,
        expected: Identity,
    ) -> Result<(Root, Vec<String>), SnapshotFailure> {
        let same_directory = || {
            self.root.stat_at(current).is_ok_and(|status| {
                status.info.kind == FileKind::Directory && status.info.identity == expected
            })
        };
        if !same_directory() {
            return Err(SnapshotFailure::mutation(current));
        }
        self.observe("artifact-scan", current);
        let listed = self.root.open_dir(current).and_then(|directory| {
            let names = directory.names_at("")?;
            Ok((directory, names))
        });
        if !same_directory() {
            return Err(SnapshotFailure::mutation(current));
        }
        match listed {
            Ok((directory, names)) if directory.identity() == expected => Ok((directory, names)),
            Ok(_) => Err(SnapshotFailure::mutation(current)),
            Err(_) => Err(SnapshotFailure::policy(CHILD_UNREADABLE).path(current)),
        }
    }
}
