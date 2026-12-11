//! Ownership of session artifact directories, shared by every pruning command.
//!
//! `<artifact root>/<session id>` is named by session id only, so two session
//! stores that share an artifact root can each hold a session of that name. A
//! directory is removed only when it belongs to the pruned store: an ownership
//! marker inside it decides, and an unmarked directory belongs to the store only
//! when the artifact root is that store's own (the user or project layout).
use crate::report::SkippedArtifact;
use noko_fsafe::{FileKind, FsafeError, Root};
use noko_session::SessionId;
use noko_sqlitex::{Database, OpenMode, SqliteOptions};
use serde::{Deserialize, Serialize};
use std::{
    cell::RefCell,
    collections::{BTreeMap, BTreeSet},
    io::ErrorKind,
    path::{Path, PathBuf},
};
use tokio_util::sync::CancellationToken;

/// File inside a session artifact directory that names its owning store.
pub const OWNER_MARKER: &str = ".noko-artifact-owner.json";
const MARKER_VERSION: u32 = 1;
const MARKER_LIMIT: u64 = 64 * 1024;

const NOT_BOUND: &str = "artifactRootNotBoundToStore";
const FOREIGN: &str = "artifactOwnedByAnotherStore";
const UNREADABLE: &str = "artifactOwnerUnreadable";

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Marker {
    version: u32,
    session_id: String,
    session_store: String,
}

/// A session store together with the roots that its layout owns.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoreRoots {
    pub session_store: PathBuf,
    pub artifact_root: PathBuf,
    pub memory_root: PathBuf,
}

impl StoreRoots {
    fn below(base: &Path) -> Self {
        Self {
            session_store: base.join("sessions"),
            artifact_root: base.join("artifacts"),
            memory_root: base.join("memory"),
        }
    }
}

fn canonical(path: &Path) -> PathBuf {
    path.canonicalize().unwrap_or_else(|_| path.to_owned())
}

/// The user store's layout below the application directory.
pub fn user_store_roots(app_root: &Path) -> StoreRoots {
    StoreRoots::below(app_root)
}

/// The project store's layout, unless the project is the home directory.
pub fn project_store_roots(home: &Path, project: &Path) -> Option<StoreRoots> {
    let project = canonical(project);
    (project != canonical(home)).then(|| StoreRoots::below(&project.join(".noko")))
}

/// The layout that owns `session_store`, if it is the user or project store.
pub fn owning_store_roots(
    session_store: &Path,
    app_root: &Path,
    home: &Path,
    project: &Path,
) -> Option<StoreRoots> {
    let store = canonical(session_store);
    [
        Some(user_store_roots(app_root)),
        project_store_roots(home, project),
    ]
    .into_iter()
    .flatten()
    .find(|roots| canonical(&roots.session_store) == store)
}

/// A session artifact directory could not be claimed.
#[derive(Debug, thiserror::Error)]
pub enum ArtifactClaimError {
    #[error("invalid session identifier")]
    InvalidSession,
    #[error("artifact directory {0} already exists and is not owned by this store")]
    NotOwned(PathBuf),
    #[error(transparent)]
    Fs(#[from] FsafeError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Io(#[from] std::io::Error),
}

/// Create `<artifact_root>/<session_id>` and record `session_store` as its owner.
///
/// Code that creates a session artifact directory must use this. An existing
/// directory is never adopted: without a marker its owner is unknown.
pub fn claim_session_artifacts(
    artifact_root: &Path,
    session_id: &str,
    session_store: &Path,
) -> Result<PathBuf, ArtifactClaimError> {
    SessionId::new(session_id).map_err(|_| ArtifactClaimError::InvalidSession)?;
    let owner = session_store.canonicalize()?;
    // An existing root keeps its permissions; a missing one is created private.
    if absent(artifact_root) {
        noko_fsafe::ensure_private_dir(artifact_root, &Default::default())?;
    }
    let directory = artifact_root.join(session_id);
    let root = Root::open(artifact_root, false, None)?;
    match root.mkdir_at(session_id, 0o700) {
        Ok(()) => {
            let marker = serde_json::to_vec(&Marker {
                version: MARKER_VERSION,
                session_id: session_id.to_owned(),
                session_store: owner.to_string_lossy().into_owned(),
            })?;
            root.write_atomic(&format!("{session_id}/{OWNER_MARKER}"), &marker, 0o600)?;
            Ok(directory)
        }
        Err(FsafeError::AlreadyExists) => match read_owner(&root, session_id) {
            Owner::Store(found) if found == owner => Ok(directory),
            _ => Err(ArtifactClaimError::NotOwned(directory)),
        },
        Err(error) => Err(error.into()),
    }
}

enum Owner {
    Unmarked,
    Store(PathBuf),
    Unreadable,
}

fn read_owner(root: &Root, session_id: &str) -> Owner {
    let name = format!("{session_id}/{OWNER_MARKER}");
    match root.stat_at(&name) {
        Err(FsafeError::Io { source, .. }) if source.kind() == ErrorKind::NotFound => {
            return Owner::Unmarked;
        }
        Ok(stat) if stat.info.kind == FileKind::Regular => {}
        _ => return Owner::Unreadable,
    }
    root.read_file(&name, MARKER_LIMIT)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Marker>(&bytes).ok())
        .filter(|marker| marker.version == MARKER_VERSION && marker.session_id == session_id)
        .map_or(Owner::Unreadable, |marker| {
            Owner::Store(PathBuf::from(marker.session_store))
        })
}

/// Failure to read the pending cleanup records of a store.
#[derive(Debug, thiserror::Error)]
pub enum PendingEntriesError {
    #[error(transparent)]
    Sqlite(#[from] rusqlite::Error),
    #[error(transparent)]
    Sqlitex(#[from] noko_sqlitex::SqlitexError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
}

/// Session id and artifact root of every cleanup that is still pending.
fn pending_entries(database: &Path) -> Result<Vec<(String, PathBuf)>, PendingEntriesError> {
    if !database.try_exists()? {
        return Ok(Vec::new());
    }
    let db = Database::open(
        database,
        OpenMode::StrictReadOnly,
        &SqliteOptions::read_only_default(),
        CancellationToken::new(),
    )?;
    let conn = db.connection();
    let exists: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='session_retention_tombstones')",
        [],
        |row| row.get(0),
    )?;
    if !exists {
        return Ok(Vec::new());
    }
    let mut statement = conn.prepare(
        "SELECT session_id, artifact_root FROM session_retention_tombstones WHERE cleanup_pending=1 ORDER BY session_id",
    )?;
    let rows = statement
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                PathBuf::from(row.get::<_, String>(1)?),
            ))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    Ok(rows)
}

/// Artifact cleanup of one pruned session store, and the directories it kept.
pub struct SessionArtifacts {
    session_store: PathBuf,
    artifact_root: PathBuf,
    /// The artifact root that `session_store` owns by layout.
    owned_root: Option<PathBuf>,
    /// Kept directories by path.
    skipped: RefCell<BTreeMap<PathBuf, SkippedArtifact>>,
    /// Sessions whose cleanup was kept pending by this run.
    retained: RefCell<BTreeSet<String>>,
}

impl SessionArtifacts {
    /// `artifact_root` is the root this run cleans; `owned_root` is the one the
    /// store owns by layout, when it has one.
    pub fn new(session_store: &Path, artifact_root: PathBuf, owned_root: Option<PathBuf>) -> Self {
        Self {
            session_store: canonical(session_store),
            artifact_root,
            owned_root,
            skipped: RefCell::default(),
            retained: RefCell::default(),
        }
    }

    /// The artifact root this run cleans.
    pub fn artifact_root(&self) -> &Path {
        &self.artifact_root
    }

    /// Why an existing entry under `root` must be kept, if it must.
    fn keep_reason(&self, root: &Path, session_id: &str) -> Option<&'static str> {
        let owner = Root::open(root, false, None)
            .ok()
            .filter(|opened| {
                opened
                    .stat_at(session_id)
                    .is_ok_and(|stat| stat.info.kind == FileKind::Directory)
            })
            .map_or(Owner::Unmarked, |opened| read_owner(&opened, session_id));
        match owner {
            Owner::Store(store) => (store != self.session_store).then_some(FOREIGN),
            Owner::Unreadable => Some(UNREADABLE),
            Owner::Unmarked => {
                let owned = self
                    .owned_root
                    .as_deref()
                    .is_some_and(|owned| canonical(owned) == canonical(root));
                (!owned).then_some(NOT_BOUND)
            }
        }
    }

    /// Record the entry of `session_id` under `root` if it has to be kept.
    fn note_at(&self, root: &Path, session_id: &str) -> bool {
        if SessionId::new(session_id).is_err() || absent(&root.join(session_id)) {
            return false;
        }
        let Some(reason) = self.keep_reason(root, session_id) else {
            return false;
        };
        let path = root.join(session_id);
        self.skipped.borrow_mut().insert(
            path.clone(),
            SkippedArtifact {
                session_id: session_id.to_owned(),
                path: path.display().to_string(),
                reason: reason.into(),
            },
        );
        true
    }

    /// Record what a live run would keep for a session selected by a preview.
    pub fn note(&self, session_id: &str) {
        self.note_at(&self.artifact_root, session_id);
    }

    /// List every kept entry of a pending cleanup in `database`, whatever
    /// artifact root it was recorded with. Returns how many pending sessions are
    /// pending only because their directory is kept.
    pub fn note_pending(&self, database: &Path) -> Result<u64, PendingEntriesError> {
        let mut kept = 0;
        for (session_id, root) in pending_entries(database)? {
            if self.note_at(&root, &session_id) {
                kept += 1;
            }
        }
        Ok(kept)
    }

    /// Remove the session directory if this store owns it. Returns false when
    /// the cleanup must stay pending.
    pub fn cleanup(&self, session_id: &str) -> bool {
        if self.note_at(&self.artifact_root, session_id) {
            self.retained.borrow_mut().insert(session_id.to_owned());
            return false;
        }
        SessionId::new(session_id).is_ok() && absent(&self.artifact_root.join(session_id))
            || remove_session_directory(&self.artifact_root, session_id)
    }

    /// Whether this run kept the cleanup of `session_id` pending on purpose.
    pub fn retained(&self, session_id: &str) -> bool {
        self.retained.borrow().contains(session_id)
    }

    /// Every kept entry noted so far, ordered by path.
    pub fn skipped(&self) -> Vec<SkippedArtifact> {
        self.skipped.borrow().values().cloned().collect()
    }
}

fn absent(path: &Path) -> bool {
    matches!(
        std::fs::symlink_metadata(path),
        Err(error) if error.kind() == ErrorKind::NotFound
    )
}

fn remove_session_directory(path: &Path, session_id: &str) -> bool {
    if SessionId::new(session_id).is_err() {
        return false;
    }
    let root = match Root::open(path, false, None) {
        Ok(root) => root,
        Err(FsafeError::Io { source, .. }) if source.kind() == ErrorKind::NotFound => {
            return true;
        }
        Err(_) => return false,
    };
    match root.stat_at(session_id) {
        Err(FsafeError::Io { source, .. }) if source.kind() == ErrorKind::NotFound => true,
        Ok(stat) if stat.info.kind == FileKind::Directory => {
            root.remove_sealed_tree(session_id).is_ok()
        }
        _ => false,
    }
}

#[cfg(test)]
mod session_directory_tests {
    use super::remove_session_directory;

    #[test]
    fn accepts_single_dot_session_ids_and_rejects_traversal() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        std::fs::create_dir(root.join("run.1")).unwrap();
        assert!(remove_session_directory(&root, "run.1"));
        assert!(!root.join("run.1").exists());
        assert!(!remove_session_directory(&root, "."));
        assert!(!remove_session_directory(&root, ".."));
        assert!(!remove_session_directory(&root, "a/b"));
        assert!(!remove_session_directory(&root, ".hidden"));
        assert!(!remove_session_directory(&root, "a..b"));
        assert!(!remove_session_directory(&root, ""));
    }
}
