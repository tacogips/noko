//! Mutable registry resolution through a locked detached execution snapshot.
use super::PinnedExecutionRoot;
use crate::{
    activation::OriginId,
    bundle::{
        noderef::{NodeRefError, SharedNodeSource},
        resolved::{
            BundleError, BundleSource, ResolvedBundle, load_pinned_bundle, materialize_payload,
        },
    },
};
use noko_dirtxn::pinfs::Detached;
use noko_flock::{LockFile, LockMode};
use noko_fsafe::{FileInfo, FileKind, FsafeError, Identity, Root};
use noko_workflow::model::{AuthoredWorkflow, NodeKind, WorkflowId};
use serde_json::Value;
use std::{
    fmt::Write,
    path::{Component, Path, PathBuf},
    sync::Arc,
};

/// Mutable registry access failures.
#[derive(Debug, thiserror::Error)]
pub enum MutableError {
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error(transparent)]
    Lock(#[from] noko_flock::FlockError),
    #[error(transparent)]
    Bundle(#[from] BundleError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    History(#[from] super::history::HistoryError),
    #[error("invalid mutable origin or registry layout")]
    Invalid,
    #[error("mutable registry requires transaction recovery")]
    RecoveryRequired,
    #[error("unauthenticated Riela backup preserved at {0}; resolve it before retrying recovery")]
    RielaBackupQuarantined(PathBuf),
    #[error("REGISTRY_CONFLICT")]
    RegistryConflict,
    #[error("operation identity conflicts with an existing receipt")]
    OperationConflict,
    #[error("registry lock is held")]
    WouldBlock,
    #[error("workflow changed before launch")]
    RevisionChangedBeforeLaunch,
    #[error(
        "derived (object-form extends) workflows cannot be registered as mutable; keep it as a \
         file workflow under the project or user workflows directory, or run it with \
         --workflow-definition-dir"
    )]
    DerivedUnsupported,
}

/// A mutable result and the revisions required for a deferred launch.
#[derive(Debug)]
pub struct MutableBundle {
    pub bundle: ResolvedBundle,
    pub origin_id: String,
    pub mutable_registry_digest: String,
    pub definition_revision: String,
}

/// A mutable registry located at its configured `temporary-workflows` directory.
#[derive(Clone)]
pub struct MutableRegistry {
    pub(crate) directory: PathBuf,
    pub(super) temporary: PathBuf,
    pub(super) history_home: PathBuf,
    pub(super) clock: std::sync::Arc<dyn noko_clock::Clock>,
}
const CATALOG_LOCK: &str = "catalog.lock";

/// An exclusive catalog lock and the roots authenticated at acquisition.
pub(crate) struct CatalogSession<'a> {
    pub(crate) owner: &'a MutableRegistry,
    pub(crate) registry: Root,
    pub(crate) state: Root,
    pub(super) catalog_identity: Identity,
    _catalog: LockFile,
}

impl MutableRegistry {
    pub(crate) fn same_configuration(&self, other: &Self) -> bool {
        self.directory.components().eq(other.directory.components())
            && self.temporary.components().eq(other.temporary.components())
            && self
                .history_home
                .components()
                .eq(other.history_home.components())
    }

    /// Construct a read-only registry without a configured history home.
    /// History-recording mutations fail until an explicit home is supplied via
    /// [`Self::with_history_home`].
    pub fn new(directory: PathBuf, temporary: PathBuf) -> Self {
        Self::with_history_home(directory, temporary, PathBuf::new())
    }
    /// Supply the user history scope explicitly, independently of workflow home.
    pub fn with_history_home(
        directory: PathBuf,
        temporary: PathBuf,
        history_home: PathBuf,
    ) -> Self {
        Self::with_history_home_and_clock(
            directory,
            temporary,
            history_home,
            std::sync::Arc::new(noko_clock::SystemClock),
        )
    }

    /// Supply a clock for deterministic history timestamps.
    pub fn with_history_home_and_clock(
        directory: PathBuf,
        temporary: PathBuf,
        history_home: PathBuf,
        clock: std::sync::Arc<dyn noko_clock::Clock>,
    ) -> Self {
        Self {
            directory,
            temporary,
            history_home,
            clock,
        }
    }
    /// Resolve and pin an existing workflow. Activation is checked against the live registry.
    pub fn open(
        &self,
        workflow_id: &str,
        active: &impl Fn(&str) -> bool,
    ) -> Result<MutableBundle, MutableError> {
        self.open_inner(Some(workflow_id), None, active)
    }
    /// Reopen only if both the selected origin and its recorded revisions still match.
    pub fn open_pinned_for_execution(
        &self,
        origin_id: &str,
        expected_mutable_registry_digest: &str,
        expected_definition_revision: &str,
        active: &impl Fn(&str) -> bool,
    ) -> Result<MutableBundle, MutableError> {
        self.open_inner(
            None,
            Some((
                origin_id,
                expected_mutable_registry_digest,
                expected_definition_revision,
            )),
            active,
        )
    }
    pub(crate) fn temporary_directory(&self) -> &Path {
        &self.temporary
    }
    pub(crate) fn origin(&self, name: &str) -> String {
        let locator = self.directory.join(name);
        OriginId::derive(
            "user",
            "workflow",
            "mutable",
            name,
            name,
            &locator.to_string_lossy(),
        )
        .0
    }
    fn open_inner(
        &self,
        workflow_id: Option<&str>,
        expected: Option<(&str, &str, &str)>,
        active: &impl Fn(&str) -> bool,
    ) -> Result<MutableBundle, MutableError> {
        if workflow_id.is_some_and(|id| !single_component(id) || id == ".registry-state") {
            return Err(MutableError::Invalid);
        }
        let session = self.catalog_session()?;
        self.open_locked(&session, workflow_id, expected, active)
    }
    pub(crate) fn catalog_session(&self) -> Result<CatalogSession<'_>, MutableError> {
        self.catalog_session_with_state_error(false)
    }
    pub(super) fn catalog_session_for_delete(&self) -> Result<CatalogSession<'_>, MutableError> {
        self.catalog_session_with_state_error(true)
    }
    fn catalog_session_with_state_error(
        &self,
        delete: bool,
    ) -> Result<CatalogSession<'_>, MutableError> {
        let registry = Root::open(&self.directory, true, None)?;
        let state = registry.open_dir(".registry-state")?;
        super::replacement::private_directory(&state).map_err(|error| match error {
            MutableError::RecoveryRequired if !delete => MutableError::Invalid,
            other => other,
        })?;
        let (catalog, catalog_identity) = catalog_lock(&state)?;
        let session = CatalogSession {
            owner: self,
            registry,
            state,
            catalog_identity,
            _catalog: catalog,
        };
        super::consolidation::recover_pending(&session)?;
        super::replacement::recover_all(&session.registry, &session.state, self)?;
        Ok(session)
    }
    pub(crate) fn open_locked(
        &self,
        session: &CatalogSession<'_>,
        workflow_id: Option<&str>,
        expected: Option<(&str, &str, &str)>,
        active: &impl Fn(&str) -> bool,
    ) -> Result<MutableBundle, MutableError> {
        self.open_with_origin_locked(session, workflow_id, expected, active, None)
    }
    /// Reuse an exact origin capability when the caller already holds that lock.
    pub(crate) fn open_with_origin_locked(
        &self,
        session: &CatalogSession<'_>,
        workflow_id: Option<&str>,
        expected: Option<(&str, &str, &str)>,
        active: &impl Fn(&str) -> bool,
        held: Option<(
            &super::delete::ActivationGuard,
            &super::registration::OriginGuard<'_, '_>,
        )>,
    ) -> Result<MutableBundle, MutableError> {
        if !std::ptr::eq(self, session.owner)
            || workflow_id.is_some_and(|id| !single_component(id) || id == ".registry-state")
        {
            return Err(MutableError::Invalid);
        }
        let registry = &session.registry;
        let state = &session.state;
        let found;
        let workflow_id = if let Some(id) = workflow_id {
            id
        } else {
            let expected_origin = expected.ok_or(MutableError::Invalid)?.0;
            let mut matched = None;
            for name in registry.names_at("")? {
                if name != ".registry-state"
                    && self.origin(&name) == expected_origin
                    && matched.replace(name).is_some()
                {
                    return Err(MutableError::Invalid);
                }
            }
            found = matched.ok_or(MutableError::RevisionChangedBeforeLaunch)?;
            &found
        };
        let origin_id = self.origin(workflow_id);
        let _origin = if let Some((activation, origin)) = held {
            if !origin.matches(session, activation, &origin_id) {
                return Err(MutableError::Invalid);
            }
            None
        } else {
            Some(lock(
                state,
                &format!("locks/{}.lock", hex(origin_id.as_bytes())),
            )?)
        };
        let (pinned, digest) = self.snapshot_locked(session)?;
        let capture_root = pinned.root().open_dir("capture")?;
        let definition_revision =
            hex(&capture_root
                .read_file(&format!("{workflow_id}/workflow.json"), 16 * 1024 * 1024)?);
        if expected
            .is_some_and(|(id, d, r)| id != origin_id || d != digest || r != definition_revision)
        {
            return Err(MutableError::RevisionChangedBeforeLaunch);
        }
        let snapshot = pinned.root().open_dir("capture")?;
        let shared = Shared {
            root: &snapshot,
            active,
        };
        let source = BundleSource::pinned(&snapshot, workflow_id)
            .map_err(BundleError::from)?
            .with_definition_capture();
        let expected_id = WorkflowId::new(workflow_id).map_err(|_| MutableError::Invalid)?;
        let mut bundle = load_pinned_bundle(
            source,
            Some(&expected_id),
            16 * 1024 * 1024,
            &shared,
            |id| BundleSource::pinned(&snapshot, id.as_str()).map_err(BundleError::from),
        )?;
        bundle.configured_workflow_directory = self.directory.join(workflow_id);
        bundle.pinned_execution = Some(pinned);
        Ok(MutableBundle {
            bundle,
            origin_id,
            mutable_registry_digest: digest,
            definition_revision,
        })
    }
    pub(crate) fn snapshot_locked(
        &self,
        session: &CatalogSession<'_>,
    ) -> Result<(Arc<PinnedExecutionRoot>, String), MutableError> {
        if !std::ptr::eq(self, session.owner) {
            return Err(MutableError::Invalid);
        }
        let registry = &session.registry;
        let capture = PinnedExecutionRoot::new(self.capture(registry)?);
        let capture_root = capture.root().open_dir("capture")?;
        let digest = tree_digest(&capture_root)?;
        let second = PinnedExecutionRoot::new(self.capture(registry)?);
        let second_digest = tree_digest(&second.root().open_dir("capture")?)?;
        drop(second);
        if digest != second_digest
            || Root::open(&self.directory, true, None)?.identity() != registry.identity()
        {
            return Err(MutableError::RevisionChangedBeforeLaunch);
        }
        capture.root().seal_execution_readonly("capture")?;
        Ok((Arc::new(capture), digest))
    }
    pub(super) fn capture(&self, root: &Root) -> Result<Detached, MutableError> {
        let detached = Detached::create(&self.temporary)?;
        let result = (|| {
            detached.root().mkdir_at("capture", 0o700)?;
            for name in root.names_at("")? {
                if name == ".registry-state" {
                    continue;
                }
                if !single_component(&name) {
                    return Err(MutableError::Invalid);
                }
                root.copy_tree(&name, detached.root(), &format!("capture/{name}"))?;
            }
            Ok(())
        })();
        if let Err(error) = result {
            let _ = detached.close();
            return Err(error);
        }
        Ok(detached)
    }
}
fn single_component(value: &str) -> bool {
    matches!(
        (
            Path::new(value).components().next(),
            Path::new(value).components().count()
        ),
        (Some(Component::Normal(_)), 1)
    )
}
fn catalog_lock(state: &Root) -> Result<(LockFile, Identity), MutableError> {
    let (file, info) = match state.stat_at(CATALOG_LOCK) {
        Ok(stat) => (open_existing_catalog_lock(state, stat.info)?, stat.info),
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            if super::consolidation::has_pending(state)? {
                return Err(MutableError::RecoveryRequired);
            }
            state.open_lock_file(CATALOG_LOCK, 0o600)?
        }
        Err(error) => return Err(error.into()),
    };
    let lock = acquire_lock(file, info)?;
    verify_catalog_lock(state, info.identity)?;
    Ok((lock, info.identity))
}

pub(super) fn verify_catalog_lock(state: &Root, expected: Identity) -> Result<(), MutableError> {
    let info = state
        .stat_at(CATALOG_LOCK)
        .map_err(|_| MutableError::RecoveryRequired)?
        .info;
    if info.identity != expected || !private_lock(info) {
        return Err(MutableError::RecoveryRequired);
    }
    Ok(())
}

// Open without CREATE once a catalog guard exists. Only retain the descriptor
// if it names the same file as the descriptor-relative observation.
#[cfg(unix)]
fn open_existing_catalog_lock(
    state: &Root,
    expected: FileInfo,
) -> Result<std::fs::File, MutableError> {
    use std::os::unix::fs::MetadataExt;

    if !private_lock(expected) {
        return Err(MutableError::Invalid);
    }
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(state.stable_path()?.join(CATALOG_LOCK))
        .map_err(|_| MutableError::RecoveryRequired)?;
    let info = file
        .metadata()
        .map_err(|_| MutableError::RecoveryRequired)?;
    if !info.is_file()
        || info.dev() != expected.identity.dev
        || info.ino() != expected.identity.ino
        || info.uid() != expected.uid
        || info.mode() & 0o077 != 0
        || info.nlink() != 1
    {
        return Err(MutableError::RecoveryRequired);
    }
    verify_catalog_lock(state, expected.identity)?;
    Ok(file)
}

#[cfg(not(unix))]
fn open_existing_catalog_lock(_: &Root, _: FileInfo) -> Result<std::fs::File, MutableError> {
    Err(FsafeError::Unsupported.into())
}

pub(super) fn lock(state: &Root, path: &str) -> Result<LockFile, MutableError> {
    let (file, info) = state.open_lock_file(path, 0o600)?;
    acquire_lock(file, info)
}

fn private_lock(info: FileInfo) -> bool {
    info.kind == FileKind::Regular
        && info.uid == noko_fsafe::current_euid()
        && info.mode & 0o077 == 0
        && info.nlink == 1
}

fn acquire_lock(file: std::fs::File, info: FileInfo) -> Result<LockFile, MutableError> {
    if !private_lock(info) {
        return Err(MutableError::Invalid);
    }
    let file = LockFile::from_file(file);
    if !file.try_lock(LockMode::Exclusive)? {
        return Err(MutableError::WouldBlock);
    }
    Ok(file)
}
pub(super) fn hex(data: &[u8]) -> String {
    let mut result = String::with_capacity(64);
    for byte in ring::digest::digest(&ring::digest::SHA256, data).as_ref() {
        let _ = write!(result, "{byte:02x}");
    }
    result
}
pub(super) fn tree_digest(root: &Root) -> Result<String, MutableError> {
    let mut context = ring::digest::Context::new(&ring::digest::SHA256);
    for entry in root.inventory()? {
        let bytes = entry.path.as_bytes();
        context.update(&(bytes.len() as u64).to_be_bytes());
        context.update(bytes);
        context.update(&[match entry.info.kind {
            FileKind::Directory => 0,
            FileKind::Regular => 1,
            _ => return Err(MutableError::Invalid),
        }]);
        context.update(&(entry.info.mode & 0o100).to_be_bytes());
        if entry.info.kind == FileKind::Regular {
            let bytes = root.read_file(&entry.path, u64::MAX - 1)?;
            context.update(&(bytes.len() as u64).to_be_bytes());
            context.update(&bytes);
        }
    }
    let mut output = String::with_capacity(64);
    for byte in context.finish().as_ref() {
        let _ = write!(output, "{byte:02x}");
    }
    Ok(output)
}
pub(super) struct Shared<'a, F> {
    pub(super) root: &'a Root,
    pub(super) active: &'a F,
}
impl<F: Fn(&str) -> bool> SharedNodeSource for Shared<'_, F> {
    fn check_activation(&self, workflow_id: &str) -> Result<(), NodeRefError> {
        if (self.active)(workflow_id) {
            Ok(())
        } else {
            Err(NodeRefError::Source("inactive".into()))
        }
    }
    fn load_node(&self, workflow_id: &str, node_id: &str) -> Result<Value, NodeRefError> {
        let run = || -> Result<Value, Box<dyn std::error::Error>> {
            let dir = self.root.open_dir(workflow_id)?;
            let workflow: AuthoredWorkflow =
                serde_json::from_slice(&dir.read_file("workflow.json", 16 * 1024 * 1024)?)?;
            let node = workflow
                .node_registry
                .iter()
                .chain(&workflow.nodes)
                .find(|n| n.id.as_str() == node_id)
                .ok_or("missing node")?;
            let NodeKind::Registry(reference) = &node.kind else {
                return Ok(serde_json::to_value(&node.kind)?);
            };
            if reference.node_file.is_some() && reference.node_ref.is_some() {
                return Err("conflicting node sources".into());
            }
            if let Some(file) = &reference.node_file {
                Ok(serde_json::from_slice(
                    &dir.read_file(file, 16 * 1024 * 1024)?,
                )?)
            } else {
                Ok(serde_json::to_value(reference)?)
            }
        };
        run().map_err(|e| NodeRefError::Source(e.to_string()))
    }
    fn materialize_node(&self, workflow_id: &str, mut node: Value) -> Result<Value, NodeRefError> {
        let source = BundleSource::pinned(self.root, workflow_id)
            .map_err(|e| NodeRefError::Source(e.to_string()))?;
        materialize_payload(&mut node, &source, 16 * 1024 * 1024)
            .map_err(|e| NodeRefError::Source(e.to_string()))?;
        Ok(node)
    }
}

#[cfg(all(test, unix))]
mod catalog_session_tests {
    use super::*;
    use crate::mutable::MutableReplacePhase;
    use std::{fs, os::unix::fs::PermissionsExt};

    #[test]
    fn public_entry_permission_errors_are_preserved() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let registry = base.join("temporary-workflows");
        let state = registry.join(".registry-state");
        fs::create_dir_all(&state).unwrap();
        fs::set_permissions(&state, fs::Permissions::from_mode(0o755)).unwrap();
        let store = MutableRegistry::new(registry, base.clone());
        assert!(matches!(
            store.open("sample", &|_| true),
            Err(MutableError::Invalid)
        ));
        assert!(matches!(
            store.replace("sample", &base, &|_| true),
            Err(MutableError::Invalid)
        ));
        assert!(matches!(
            store.delete("sample"),
            Err(MutableError::RecoveryRequired)
        ));
    }

    #[test]
    fn locked_session_reuses_read_excludes_public_access_and_recovers() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let registry = base.join("temporary-workflows");
        let state = registry.join(".registry-state");
        fs::create_dir_all(state.join("locks")).unwrap();
        fs::create_dir_all(state.join("transactions")).unwrap();
        fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(
            state.join("transactions"),
            fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        fs::create_dir(base.join("history")).unwrap();
        fs::create_dir(registry.join("sample")).unwrap();
        fs::write(registry.join("sample/workflow.json"), r#"{"id":"sample"}"#).unwrap();
        let candidate = base.join("candidate");
        fs::create_dir(&candidate).unwrap();
        fs::write(
            candidate.join("workflow.json"),
            r#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#,
        )
        .unwrap();
        let store =
            MutableRegistry::with_history_home(registry, base.clone(), base.join("history"));
        let session = store.catalog_session().unwrap();
        let activation = session.activation_guard().unwrap();
        let origin = session.lock_origin(&activation, "sample").unwrap();
        let guarded = store
            .open_with_origin_locked(
                &session,
                Some("sample"),
                None,
                &|_| true,
                Some((&activation, &origin)),
            )
            .unwrap();
        assert_eq!(guarded.bundle.workflow.id.as_str(), "sample");
        assert!(matches!(
            store.open("sample", &|_| true),
            Err(MutableError::WouldBlock)
        ));
        assert!(matches!(
            store.open_with_origin_locked(
                &session,
                Some("other"),
                None,
                &|_| true,
                Some((&activation, &origin)),
            ),
            Err(MutableError::Invalid)
        ));
        drop(guarded);
        drop(origin);
        drop(activation);
        let first = store
            .open_locked(&session, Some("sample"), None, &|_| true)
            .unwrap();
        assert_eq!(first.bundle.workflow.id.as_str(), "sample");
        assert!(matches!(
            store.open("sample", &|_| true),
            Err(MutableError::WouldBlock)
        ));
        drop(first);
        store
            .replace_locked(&session, "sample", &candidate, &|_| true)
            .unwrap();
        let updated = store
            .open_locked(&session, Some("sample"), None, &|_| true)
            .unwrap();
        assert_eq!(updated.bundle.workflow.nodes.len(), 1);
        assert!(matches!(
            store.open("sample", &|_| true),
            Err(MutableError::WouldBlock)
        ));
        drop(updated);
        drop(session);
        assert!(
            store
                .replace_with_hook("sample", &candidate, &|_| true, &|phase| {
                    if phase == MutableReplacePhase::Prepared {
                        Err(MutableError::Invalid)
                    } else {
                        Ok(())
                    }
                })
                .is_err()
        );
        assert!(store.open("sample", &|_| true).is_ok());
    }
}
