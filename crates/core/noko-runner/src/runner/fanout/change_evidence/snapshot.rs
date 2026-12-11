//! Selection validation and no-follow source snapshots.

use std::collections::BTreeSet;
use std::io::{ErrorKind, Read};

use base64::Engine as _;
use noko_fsafe::{FileKind, FsafeError, Root, StatInfo};
use serde_json::{Map, Value, json};

use super::{
    ARTIFACT_ROOT_LIMIT, SOURCE_ENTRY_LIMIT, SOURCE_FILE_BYTE_LIMIT, SOURCE_PATH_LIMIT,
    SOURCE_TOTAL_BYTE_LIMIT, SnapshotFailure,
};

const UNREADABLE: &str = "fanout snapshot refuses unreadable entries";
const SYMLINK_ANCESTRY: &str = "fanout change tracking refuses symlink ancestry";

#[cfg(test)]
pub(super) type ObservationHook = Box<dyn Fn(&str) + Send + Sync>;

/// Coarse class of a filesystem error.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum ErrorClass {
    Missing,
    Denied,
    Symlink,
    Other,
}

pub(super) fn classify(error: &FsafeError) -> ErrorClass {
    match error {
        FsafeError::Symlink => ErrorClass::Symlink,
        FsafeError::Io { source, .. } => match source.kind() {
            ErrorKind::NotFound => ErrorClass::Missing,
            ErrorKind::PermissionDenied => ErrorClass::Denied,
            _ => ErrorClass::Other,
        },
        _ => ErrorClass::Other,
    }
}

pub(super) fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

pub(super) fn permissions(status: &StatInfo) -> u32 {
    status.info.mode & 0o7777
}

fn same_entry(before: &StatInfo, after: &StatInfo) -> bool {
    before.info.identity == after.info.identity
        && before.info.mode == after.info.mode
        && before.info.size == after.info.size
        && before.mtime_ns == after.mtime_ns
}

pub(super) fn validate_path(path: &str) -> Result<(), SnapshotFailure> {
    let unsafe_part = path
        .split('/')
        .any(|part| matches!(part, "" | "." | ".." | ".git"));
    if path.starts_with('/') || unsafe_part || path.contains('\0') {
        return Err(SnapshotFailure::policy("unsafe fanout change tracking path").path(path));
    }
    Ok(())
}

/// Observes the workspace through a pinned root.
pub(super) struct Scanner<'a> {
    pub(super) root: &'a Root,
    /// Workspace-relative evidence directory.
    pub(super) evidence: &'a str,
    #[cfg(test)]
    pub(super) hook: Option<&'a ObservationHook>,
}

impl Scanner<'_> {
    #[cfg_attr(not(test), allow(clippy::unused_self))]
    pub(super) fn observe(&self, _kind: &str, _path: &str) {
        #[cfg(test)]
        if let Some(hook) = self.hook {
            hook(&format!("{_kind}:{_path}"));
        }
    }

    /// `lstat` an entry; `None` means missing and allowed to be.
    pub(super) fn status(
        &self,
        path: &str,
        missing_allowed: bool,
    ) -> Result<Option<StatInfo>, SnapshotFailure> {
        match self.root.stat_at(path) {
            Ok(status) => Ok(Some(status)),
            Err(error) => match classify(&error) {
                ErrorClass::Missing if missing_allowed => Ok(None),
                ErrorClass::Missing => Err(SnapshotFailure::mutation(path)),
                ErrorClass::Denied => Err(SnapshotFailure::policy(UNREADABLE).path(path)),
                ErrorClass::Symlink => Err(SnapshotFailure::policy(SYMLINK_ANCESTRY).path(path)),
                ErrorClass::Other => Err(SnapshotFailure::filesystem(error, path)),
            },
        }
    }

    pub(super) fn reject_symlink_components(&self, path: &str) -> Result<(), SnapshotFailure> {
        let ends = path
            .match_indices('/')
            .map(|(index, _)| index)
            .chain([path.len()]);
        for end in ends {
            let prefix = &path[..end];
            match self.status(prefix, true)? {
                Some(status) if status.info.kind == FileKind::Symlink => {
                    return Err(SnapshotFailure::policy(SYMLINK_ANCESTRY).path(prefix));
                }
                Some(_) => {}
                None => break,
            }
        }
        Ok(())
    }

    /// Fail unless the entry is still exactly what `initial` described.
    pub(super) fn require_unchanged(
        &self,
        path: &str,
        initial: &StatInfo,
    ) -> Result<(), SnapshotFailure> {
        self.reject_symlink_components(path)?;
        match self.status(path, false)? {
            Some(after) if same_entry(initial, &after) => Ok(()),
            _ => Err(SnapshotFailure::mutation(path)),
        }
    }

    /// Open a regular file and confirm it is the entry `initial` described.
    pub(super) fn open_regular(
        &self,
        path: &str,
        initial: &StatInfo,
        unreadable: &str,
    ) -> Result<Box<dyn Read + Send>, SnapshotFailure> {
        match self.root.open_bounded_reader(path, u64::MAX) {
            Ok((reader, identity, size))
                if identity == initial.info.identity && size == initial.info.size =>
            {
                Ok(reader)
            }
            Ok(_) => Err(SnapshotFailure::mutation(path)),
            Err(error) => Err(match classify(&error) {
                ErrorClass::Symlink => {
                    SnapshotFailure::policy("fanout snapshot refuses symlink entries").path(path)
                }
                ErrorClass::Denied => SnapshotFailure::policy(unreadable).path(path),
                _ => SnapshotFailure::mutation(path),
            }),
        }
    }

    /// A directory must be both listable and searchable.
    pub(super) fn list_directory(
        &self,
        path: &str,
        unreadable: &str,
    ) -> Result<Vec<String>, SnapshotFailure> {
        let failure = |error: FsafeError| match classify(&error) {
            ErrorClass::Denied => SnapshotFailure::policy(unreadable).path(path),
            ErrorClass::Missing | ErrorClass::Symlink => SnapshotFailure::mutation(path),
            ErrorClass::Other => SnapshotFailure::filesystem(error, path),
        };
        let directory = self.root.open_dir(path).map_err(failure)?;
        // Looking up any name requires search permission on the directory.
        if let Err(error) = directory.stat_at(".noko-search-probe")
            && classify(&error) == ErrorClass::Denied
        {
            return Err(failure(error));
        }
        directory.names_at("").map_err(failure)
    }

    pub(super) fn validate_selection(
        &self,
        paths: &[String],
        artifact_roots: &[String],
    ) -> Result<(), SnapshotFailure> {
        if artifact_roots.len() > ARTIFACT_ROOT_LIMIT {
            return Err(SnapshotFailure::policy(format!(
                "fanout change tracking requires at most {ARTIFACT_ROOT_LIMIT} artifact roots"
            ))
            .selection("artifact")
            .bounds(artifact_roots.len() as u64, ARTIFACT_ROOT_LIMIT as u64));
        }
        let sources: BTreeSet<&str> = paths.iter().map(String::as_str).collect();
        let artifacts: BTreeSet<&str> = artifact_roots.iter().map(String::as_str).collect();
        let inside = |path: &str, parent: &str| {
            path.strip_prefix(parent)
                .is_some_and(|rest| rest.starts_with('/'))
        };
        for &artifact in &artifacts {
            validate_path(artifact).map_err(|f| f.annotated("artifact", artifact))?;
            let reject = |reason: &str, root: &str, path: &str| {
                Err(SnapshotFailure::policy(reason)
                    .selection("artifact")
                    .root(root)
                    .path(path))
            };
            if artifact == self.evidence || inside(self.evidence, artifact) {
                return reject(
                    "fanout artifact selection contains its evidence directory",
                    artifact,
                    artifact,
                );
            }
            for &source in &sources {
                if source == artifact {
                    return reject(
                        "fanout artifact root duplicates a source snapshot path",
                        artifact,
                        source,
                    );
                }
                if inside(artifact, source) {
                    return reject(
                        "fanout artifact root is inside a source snapshot root",
                        source,
                        artifact,
                    );
                }
            }
            if let Some(&other) = artifacts.iter().find(|&&other| inside(artifact, other)) {
                return reject("fanout artifact roots overlap", other, artifact);
            }
        }
        Ok(())
    }

    /// Snapshot all source paths, returning entries and total file bytes.
    pub(super) fn snapshot(
        &self,
        paths: &[String],
    ) -> Result<(Map<String, Value>, u64), SnapshotFailure> {
        if paths.is_empty() || paths.len() > SOURCE_PATH_LIMIT {
            return Err(SnapshotFailure::policy(format!(
                "fanout change tracking requires 1...{SOURCE_PATH_LIMIT} paths"
            ))
            .selection("source")
            .bounds(paths.len() as u64, SOURCE_PATH_LIMIT as u64));
        }
        let mut result = Map::new();
        let mut total = 0;
        for path in paths.iter().collect::<BTreeSet<_>>() {
            self.snapshot_root(path, &mut result, &mut total)
                .map_err(|f| f.annotated("source", path))?;
        }
        Ok((result, total))
    }

    fn snapshot_root(
        &self,
        path: &str,
        result: &mut Map<String, Value>,
        total: &mut u64,
    ) -> Result<(), SnapshotFailure> {
        validate_path(path)?;
        let contains_evidence = self
            .evidence
            .strip_prefix(path)
            .is_some_and(|rest| rest.is_empty() || rest.starts_with('/'));
        if contains_evidence {
            return Err(SnapshotFailure::policy(
                "fanout selection contains its evidence directory",
            )
            .path(path));
        }
        self.snapshot_entry(path, true, result, total)
    }

    fn snapshot_entry(
        &self,
        path: &str,
        declared: bool,
        result: &mut Map<String, Value>,
        total: &mut u64,
    ) -> Result<(), SnapshotFailure> {
        if result.contains_key(path) {
            return Ok(());
        }
        validate_path(path)?;
        if result.len() >= SOURCE_ENTRY_LIMIT {
            return Err(SnapshotFailure::policy(format!(
                "fanout snapshot exceeds {SOURCE_ENTRY_LIMIT} entries"
            ))
            .path(path)
            .bounds(result.len() as u64 + 1, SOURCE_ENTRY_LIMIT as u64));
        }
        self.reject_symlink_components(path)?;
        let Some(initial) = self.status(path, declared)? else {
            result.insert(path.to_owned(), json!({"kind": "missing"}));
            return Ok(());
        };
        match initial.info.kind {
            FileKind::Directory => {
                let children = self.list_directory(path, UNREADABLE)?;
                result.insert(
                    path.to_owned(),
                    json!({"kind": "directory", "mode": permissions(&initial), "children": children}),
                );
                self.observe("directory", path);
                for child in &children {
                    self.snapshot_entry(&format!("{path}/{child}"), false, result, total)?;
                }
                self.require_unchanged(path, &initial)?;
                if self.list_directory(path, UNREADABLE)? != children {
                    return Err(SnapshotFailure::mutation(path));
                }
                self.reject_symlink_components(path)
            }
            FileKind::Regular => {
                let entry = self.snapshot_file(path, &initial, total)?;
                result.insert(path.to_owned(), entry);
                Ok(())
            }
            _ => Err(SnapshotFailure::policy("fanout snapshot refuses special entries").path(path)),
        }
    }

    fn snapshot_file(
        &self,
        path: &str,
        initial: &StatInfo,
        total: &mut u64,
    ) -> Result<Value, SnapshotFailure> {
        let reader = self.open_regular(path, initial, UNREADABLE)?;
        let size = initial.info.size;
        if size > SOURCE_FILE_BYTE_LIMIT {
            return Err(SnapshotFailure::policy(
                "fanout change tracking requires files up to 8 MB",
            )
            .path(path)
            .bounds(size, SOURCE_FILE_BYTE_LIMIT));
        }
        if *total > SOURCE_TOTAL_BYTE_LIMIT - size {
            return Err(SnapshotFailure::policy("fanout snapshot exceeds 64 MB")
                .path(path)
                .bounds(*total + size, SOURCE_TOTAL_BYTE_LIMIT));
        }
        let mut bytes = Vec::new();
        reader
            .take(size)
            .read_to_end(&mut bytes)
            .map_err(|error| SnapshotFailure::filesystem(error, path))?;
        self.observe("file", path);
        self.require_unchanged(path, initial)?;
        if bytes.len() as u64 != size {
            return Err(SnapshotFailure::mutation(path));
        }
        *total += size;
        let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
        Ok(json!({
            "kind": "file",
            "sha256": hex(digest.as_ref()),
            "mode": permissions(initial),
            "contentBase64": base64::engine::general_purpose::STANDARD.encode(&bytes),
        }))
    }
}
