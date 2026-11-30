//! Durable mutable replacement and fail-closed recovery.
use super::store::{CatalogSession, MutableError, MutableRegistry, Shared, hex, lock, tree_digest};
use crate::bundle::resolved::{BundleError, BundleSource, load_pinned_bundle};
use noko_dirtxn::dirtxn::{MutablePhase, RegistryRecovery, decide_mutable_recovery};
use noko_fsafe::{Identity, Root, SyncMode};
use noko_workflow::model::WorkflowId;
use serde::{Deserialize, Serialize};
use std::path::Path;

/// Persisted boundaries at which a replacement may be interrupted.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub enum MutableReplacePhase {
    Prepared,
    MovingOriginal,
    OriginalBackedUp,
    PublishingReplacement,
    ReplacementPublished,
    /// Authenticated original restored; cleanup may be retried.
    CleanupRestored,
    /// Authenticated replacement published; cleanup may be retried.
    CleanupPublished,
    /// Hook boundary after durable retirement proof.
    RetirementPrepared,
    /// Hook boundary after retirement rename and sync.
    RetirementRenamed,
    /// Hook boundary after retirement removal and sync.
    RetirementRemoved,
}
impl MutableReplacePhase {
    fn decision(self) -> Option<MutablePhase> {
        Some(match self {
            Self::Prepared => MutablePhase::Prepared,
            Self::MovingOriginal => MutablePhase::MovingOriginal,
            Self::OriginalBackedUp => MutablePhase::OriginalBackedUp,
            Self::PublishingReplacement => MutablePhase::PublishingReplacement,
            Self::ReplacementPublished => MutablePhase::ReplacementPublished,
            Self::CleanupRestored
            | Self::CleanupPublished
            | Self::RetirementPrepared
            | Self::RetirementRenamed
            | Self::RetirementRemoved => return None,
        })
    }
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    id: String,
    workflow_id: String,
    phase: MutableReplacePhase,
    before: String,
    after: String,
    #[serde(default, skip_serializing_if = "is_false")]
    history: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    history_home: Option<HistoryHome>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    history_binding: Option<super::history::HistoryBinding>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    retirement: Option<super::retirement::Proof>,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct HistoryHome {
    path: String,
    dev: u64,
    ino: u64,
}
pub(super) fn history_home(owner: &MutableRegistry) -> Result<HistoryHome, MutableError> {
    let path = owner
        .history_home
        .to_str()
        .ok_or(MutableError::Invalid)?
        .to_owned();
    let identity = Root::open(&owner.history_home, true, None)?.identity();
    Ok(HistoryHome {
        path,
        dev: identity.dev,
        ino: identity.ino,
    })
}
pub(super) fn verify_history_home(
    owner: &MutableRegistry,
    expected: &HistoryHome,
) -> Result<(), MutableError> {
    let actual = history_home(owner)?;
    if actual.path != expected.path || actual.dev != expected.dev || actual.ino != expected.ino {
        return Err(MutableError::RecoveryRequired);
    }
    Ok(())
}
fn verify_history_binding(
    owner: &MutableRegistry,
    state: &Root,
    record: &Record,
) -> Result<(), MutableError> {
    if record.history {
        verify_history_home(
            owner,
            record
                .history_home
                .as_ref()
                .ok_or(MutableError::RecoveryRequired)?,
        )?;
        let current = super::history::selected_binding(
            &owner.history_home,
            &owner.directory,
            state,
            &record.workflow_id,
        )?;
        if Some(&current) != record.history_binding.as_ref() {
            return Err(MutableError::RecoveryRequired);
        }
    }
    Ok(())
}
fn is_false(value: &bool) -> bool {
    !value
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Envelope {
    record: Record,
    checksum: String,
}
fn persist(state: &Root, record: &Record) -> Result<(), MutableError> {
    let bytes = serde_json::to_vec(record)?;
    let envelope = Envelope {
        record: record.clone(),
        checksum: hex(&bytes),
    };
    let temporary = format!("record-staging/{}.json", uuid::Uuid::new_v4());
    state.write_atomic(&temporary, &serde_json::to_vec(&envelope)?, 0o600)?;
    state.rename_at(&temporary, &format!("transactions/{}.json", record.id))?;
    state
        .open_dir("record-staging")?
        .sync_dir(SyncMode::StandardFsync)?;
    state
        .open_dir("transactions")?
        .sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}
fn phase(
    state: &Root,
    record: &mut Record,
    next: MutableReplacePhase,
    hook: &impl Fn(MutableReplacePhase) -> Result<(), MutableError>,
) -> Result<(), MutableError> {
    record.phase = next;
    persist(state, record)?;
    hook(next)
}
pub(super) fn sync(registry: &Root, state: &Root) -> Result<(), MutableError> {
    registry.sync_dir(SyncMode::StandardFsync)?;
    state
        .open_dir("staging")?
        .sync_dir(SyncMode::StandardFsync)?;
    state
        .open_dir("backups")?
        .sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}
pub(super) fn exists(root: &Root, name: &str) -> Result<bool, MutableError> {
    Ok(root.names_at("")?.iter().any(|v| v == name))
}
fn remove_dir(root: &Root, path: &str) -> Result<(), MutableError> {
    root.remove_sealed_tree(path)?;
    Ok(())
}
// The deferred execution digest intentionally captures only executable semantics.
// Transactions also authenticate permissions so recovery rejects chmod tampering.
pub(super) fn transaction_digest(root: &Root) -> Result<String, MutableError> {
    let mut bytes = Vec::new();
    bytes.extend_from_slice(tree_digest(root)?.as_bytes());
    bytes.extend_from_slice(&(root.stat_at("")?.info.mode & 0o7777).to_be_bytes());
    for entry in root.inventory()? {
        bytes.extend_from_slice(&(entry.path.len() as u64).to_be_bytes());
        bytes.extend_from_slice(entry.path.as_bytes());
        bytes.extend_from_slice(&(entry.info.mode & 0o7777).to_be_bytes());
    }
    Ok(hex(&bytes))
}
pub(super) fn private_directory(root: &Root) -> Result<(), MutableError> {
    let info = root.stat_at("")?.info;
    if info.uid != noko_fsafe::current_euid() || info.mode & 0o077 != 0 {
        return Err(MutableError::RecoveryRequired);
    }
    Ok(())
}
pub(super) fn ensure_layout(state: &Root) -> Result<(), MutableError> {
    for name in ["staging", "backups", "record-staging", "retirement"] {
        if !exists(state, name)? {
            state.mkdir_at(name, 0o700)?;
            state.sync_dir(SyncMode::StandardFsync)?;
        }
        private_directory(&state.open_dir(name)?)?;
    }
    private_directory(&state.open_dir("transactions")?)?;
    Ok(())
}
const DEFINITION_LIMIT: u64 = 512 * 1024;
const BUNDLE_DEFINITION_LIMIT: u64 = 16 * 1024 * 1024;

type Transform<'a> = dyn Fn(&[u8], &Root) -> Result<Vec<u8>, MutableError> + 'a;

enum Change<'a> {
    Directory(&'a Path),
    GuardedDirectory {
        path: &'a Path,
        expected: &'a str,
        identity: Identity,
    },
    Definition {
        expected: &'a str,
        target: Option<(Identity, bool)>,
        transform: &'a Transform<'a>,
    },
}

impl Change<'_> {
    fn expected_revision(&self) -> Option<&str> {
        match self {
            Self::Directory(_) => None,
            Self::GuardedDirectory { expected, .. } | Self::Definition { expected, .. } => {
                Some(expected)
            }
        }
    }
}

pub(super) fn require_revision(root: &Root, expected: &str) -> Result<Vec<u8>, MutableError> {
    let bytes = root.read_file("workflow.json", DEFINITION_LIMIT)?;
    if hex(&bytes) != expected {
        return Err(MutableError::RegistryConflict);
    }
    Ok(bytes)
}

struct Workspace(Option<noko_dirtxn::pinfs::Detached>);
impl Workspace {
    fn root(&self) -> &Root {
        self.0.as_ref().expect("live workspace").root()
    }
    fn close(mut self) -> Result<(), MutableError> {
        if let Some(workspace) = self.0.take() {
            workspace.close()?;
        }
        Ok(())
    }
}
impl Drop for Workspace {
    fn drop(&mut self) {
        if let Some(workspace) = self.0.take() {
            let _ = workspace.close();
        }
    }
}

impl MutableRegistry {
    /// Replace an existing mutable workflow with a validated authored directory.
    pub fn replace(
        &self,
        workflow_id: &str,
        source: &Path,
        active: &impl Fn(&str) -> bool,
    ) -> Result<(), MutableError> {
        super::validate_workflow_id(workflow_id).map_err(|_| MutableError::Invalid)?;
        let session = self.catalog_session()?;
        self.replace_locked(&session, workflow_id, source, active)
    }
    /// Replace while reporting durable phase boundaries; an error leaves recovery to the next locked access.
    pub fn replace_with_hook(
        &self,
        workflow_id: &str,
        source: &Path,
        active: &impl Fn(&str) -> bool,
        hook: &impl Fn(MutableReplacePhase) -> Result<(), MutableError>,
    ) -> Result<(), MutableError> {
        self.replace_inner(workflow_id, Change::Directory(source), active, hook)
            .map(|_| ())
    }

    pub(crate) fn update_bundle_definition(
        &self,
        workflow_id: &str,
        expected: &str,
        active: &impl Fn(&str) -> bool,
        transform: &impl Fn(&[u8], &Root) -> Result<Vec<u8>, MutableError>,
    ) -> Result<String, MutableError> {
        self.replace_inner(
            workflow_id,
            Change::Definition {
                expected,
                target: None,
                transform,
            },
            active,
            &|_| Ok(()),
        )
    }

    pub(crate) fn update_configured_definition_locked(
        &self,
        session: &CatalogSession<'_>,
        (workflow_id, identity, expected, require_active): (&str, Identity, &str, bool),
        active: &impl Fn(&str) -> bool,
        transform: &impl Fn(&[u8], &Root) -> Result<Vec<u8>, MutableError>,
    ) -> Result<String, MutableError> {
        self.replace_inner_locked(
            session,
            workflow_id,
            Change::Definition {
                expected,
                target: Some((identity, require_active)),
                transform,
            },
            active,
            &|_| Ok(()),
        )
    }

    fn replace_inner(
        &self,
        workflow_id: &str,
        change: Change<'_>,
        active: &impl Fn(&str) -> bool,
        hook: &impl Fn(MutableReplacePhase) -> Result<(), MutableError>,
    ) -> Result<String, MutableError> {
        super::validate_workflow_id(workflow_id).map_err(|_| MutableError::Invalid)?;
        let session = self.catalog_session()?;
        self.replace_inner_locked(&session, workflow_id, change, active, hook)
    }

    pub(crate) fn replace_locked(
        &self,
        session: &CatalogSession<'_>,
        workflow_id: &str,
        source: &Path,
        active: &impl Fn(&str) -> bool,
    ) -> Result<(), MutableError> {
        self.replace_inner_locked(
            session,
            workflow_id,
            Change::Directory(source),
            active,
            &|_| Ok(()),
        )
        .map(|_| ())
    }

    pub(crate) fn update_directory_locked(
        &self,
        session: &CatalogSession<'_>,
        workflow_id: &str,
        identity: Identity,
        expected: &str,
        source: &Path,
        active: &impl Fn(&str) -> bool,
    ) -> Result<super::MutableRegistration, MutableError> {
        let workflow = WorkflowId::new(workflow_id).map_err(|_| MutableError::Invalid)?;
        let definition_revision = self.replace_inner_locked(
            session,
            workflow_id,
            Change::GuardedDirectory {
                path: source,
                expected,
                identity,
            },
            active,
            &|_| Ok(()),
        )?;
        Ok(super::MutableRegistration {
            workflow_id: workflow,
            origin_id: self.origin(workflow_id),
            definition_revision,
        })
    }

    fn replace_inner_locked(
        &self,
        session: &CatalogSession<'_>,
        workflow_id: &str,
        change: Change<'_>,
        active: &impl Fn(&str) -> bool,
        hook: &impl Fn(MutableReplacePhase) -> Result<(), MutableError>,
    ) -> Result<String, MutableError> {
        if !std::ptr::eq(self, session.owner) {
            return Err(MutableError::Invalid);
        }
        super::validate_workflow_id(workflow_id).map_err(|_| MutableError::Invalid)?;
        let registry = &session.registry;
        let state = &session.state;
        let expected_identity = match change {
            Change::GuardedDirectory { identity, .. }
            | Change::Definition {
                target: Some((identity, _)),
                ..
            } => Some(identity),
            _ => None,
        };
        // Guarded configured updates share the catalog -> activation -> origin order.
        let activation = expected_identity
            .is_some()
            .then(|| session.activation_guard())
            .transpose()?;
        let _origin = lock(
            state,
            &format!("locks/{}.lock", hex(self.origin(workflow_id).as_bytes())),
        )?;
        if !exists(registry, workflow_id)? {
            return Err(if expected_identity.is_some() {
                MutableError::RegistryConflict
            } else {
                MutableError::Invalid
            });
        }
        let live = registry.open_dir(workflow_id)?;
        if expected_identity.is_some_and(|identity| identity != live.identity()) {
            return Err(MutableError::RegistryConflict);
        }
        if matches!(
            change,
            Change::Definition {
                target: Some((_, true)),
                ..
            }
        ) && let Some(guard) = &activation
            && super::delete::get(
                guard,
                &crate::activation::OriginId(self.origin(workflow_id)),
            )?
            .is_some()
        {
            return Err(MutableError::RegistryConflict);
        }
        if let Some(expected) = change.expected_revision() {
            require_revision(&live, expected)?;
        }
        let before = transaction_digest(&live)?;
        let detached = if let Some(expected) = change.expected_revision() {
            let workspace = Workspace(Some(noko_dirtxn::pinfs::Detached::create(&self.temporary)?));
            let result = (|| {
                registry.copy_tree(workflow_id, workspace.root(), "bundle")?;
                let copy = workspace.root().open_dir("bundle")?;
                let persisted = require_revision(&copy, expected)?;
                if let Change::Definition { transform, .. } = change {
                    let replacement = transform(&persisted, &copy)?;
                    if replacement.len() as u64 > DEFINITION_LIMIT {
                        return Err(MutableError::Invalid);
                    }
                    copy.write_atomic("workflow.json", &replacement, 0o600)?;
                    return Ok(Some(hex(&replacement)));
                }
                Ok(None)
            })();
            match result {
                Ok(revision) => Some((workspace, revision)),
                Err(error) => {
                    workspace.close()?;
                    return Err(error);
                }
            }
        } else {
            None
        };
        let (input, expected_replacement_revision) = match change {
            Change::Directory(path) => (Root::open(path, true, None)?, None),
            Change::GuardedDirectory { path, .. } => {
                let input = Root::open(path, true, None)?;
                let revision = hex(&input.read_file("workflow.json", DEFINITION_LIMIT)?);
                (input, Some(revision))
            }
            Change::Definition { .. } => {
                let (workspace, revision) = detached.as_ref().ok_or(MutableError::Invalid)?;
                (workspace.root().open_dir("bundle")?, revision.clone())
            }
        };
        ensure_layout(state)?;
        let id = uuid::Uuid::new_v4().to_string();
        let staging = format!("staging/{id}");
        let backup = format!(".registry-state/backups/{id}");
        if let Err(error) = input.copy_tree("", state, &staging) {
            if exists(&state.open_dir("staging")?, &id)? {
                remove_dir(state, &staging)?;
            }
            return Err(error.into());
        }
        let validation = (|| -> Result<(String, String), MutableError> {
            state.sync_tree(&staging, SyncMode::StandardFsync)?;
            state
                .open_dir("staging")?
                .sync_dir(SyncMode::StandardFsync)?;
            let staged_root = state.open_dir(&staging)?;
            let definition_limit = if expected_replacement_revision.is_some() {
                DEFINITION_LIMIT
            } else {
                BUNDLE_DEFINITION_LIMIT
            };
            let definition = staged_root.read_file("workflow.json", definition_limit)?;
            let revision = hex(&definition);
            if expected_replacement_revision
                .as_ref()
                .is_some_and(|expected| expected != &revision)
            {
                return Err(MutableError::RegistryConflict);
            }
            noko_workflow::validate::validate_authored_bytes(&definition)
                .map_err(|_| MutableError::Invalid)?;
            let after = transaction_digest(&staged_root)?;
            // Validate against a detached registry with the staged candidate substituted.
            let detached = self.capture(registry)?;
            let candidate = (|| -> Result<(), MutableError> {
                let capture = detached.root().open_dir("capture")?;
                remove_dir(&capture, workflow_id)?;
                state.copy_tree(&staging, &capture, workflow_id)?;
                let definition_activation = activation.as_ref().filter(|_| {
                    matches!(
                        change,
                        Change::Definition {
                            target: Some(_),
                            ..
                        }
                    )
                });
                let is_active = |id: &str| {
                    active(id)
                        && definition_activation.is_none_or(|guard| {
                            super::delete::get(guard, &crate::activation::OriginId(self.origin(id)))
                                .is_ok_and(|record| record.is_none())
                        })
                };
                let shared = Shared {
                    root: &capture,
                    active: &is_active,
                };
                let source =
                    BundleSource::pinned(&capture, workflow_id).map_err(BundleError::from)?;
                let expected = WorkflowId::new(workflow_id).map_err(|_| MutableError::Invalid)?;
                load_pinned_bundle(
                    source,
                    Some(&expected),
                    BUNDLE_DEFINITION_LIMIT,
                    &shared,
                    |id| BundleSource::pinned(&capture, id.as_str()).map_err(BundleError::from),
                )?;
                Ok(())
            })();
            detached.close()?;
            candidate?;
            let current = registry.open_dir(workflow_id)?;
            if let Some(identity) = expected_identity {
                if identity != current.identity() {
                    return Err(MutableError::RegistryConflict);
                }
                require_revision(
                    &current,
                    change.expected_revision().ok_or(MutableError::Invalid)?,
                )?;
            }
            let staged = state.open_dir(&staging)?;
            if let Some(expected) = expected_replacement_revision.as_deref() {
                require_revision(&staged, expected)?;
            }
            if transaction_digest(&current)? != before || transaction_digest(&staged)? != after {
                return Err(MutableError::Invalid);
            }
            Ok((after, revision))
        })();
        let (after, revision) = match validation {
            Ok(validated) => validated,
            Err(error) => {
                remove_dir(state, &staging)?;
                return Err(error);
            }
        };
        let bound_history_home = history_home(self)?;
        if let Err(error) = super::history::capture(
            (&self.history_home, self.clock.as_ref()),
            &self.directory,
            registry,
            state,
            workflow_id,
            &id,
            true,
        ) {
            remove_dir(state, &staging)?;
            return Err(error.into());
        }
        verify_history_home(self, &bound_history_home)?;
        let current = registry.open_dir(workflow_id)?;
        if expected_identity.is_some_and(|identity| identity != current.identity())
            || transaction_digest(&current)? != before
        {
            return Err(MutableError::RecoveryRequired);
        }
        let history_binding = super::history::selected_binding(
            &self.history_home,
            &self.directory,
            state,
            workflow_id,
        )?;
        let mut record = Record {
            id,
            workflow_id: workflow_id.into(),
            phase: MutableReplacePhase::Prepared,
            before,
            after,
            history: true,
            history_home: Some(bound_history_home),
            history_binding: Some(history_binding),
            retirement: None,
        };
        persist(state, &record)?;
        hook(MutableReplacePhase::Prepared)?;
        phase(
            state,
            &mut record,
            MutableReplacePhase::MovingOriginal,
            hook,
        )?;
        registry.rename_exclusive(workflow_id, &backup)?;
        sync(registry, state)?;
        phase(
            state,
            &mut record,
            MutableReplacePhase::OriginalBackedUp,
            hook,
        )?;
        phase(
            state,
            &mut record,
            MutableReplacePhase::PublishingReplacement,
            hook,
        )?;
        registry.rename_exclusive(&format!(".registry-state/{staging}"), workflow_id)?;
        sync(registry, state)?;
        if transaction_digest(&registry.open_dir(workflow_id)?)? != record.after {
            return Err(MutableError::Invalid);
        }
        phase(
            state,
            &mut record,
            MutableReplacePhase::ReplacementPublished,
            hook,
        )?;
        recover_one(registry, state, self, &record, hook)?;
        if let Some((workspace, _)) = detached {
            workspace.close()?;
        }
        Ok(revision)
    }
}
enum PendingRecord {
    Replace(Record),
    Delete(super::delete::Record),
    Register(super::registration::Record),
}
impl PendingRecord {
    fn workflow_id(&self) -> &str {
        match self {
            Self::Replace(record) => &record.workflow_id,
            Self::Delete(record) => &record.workflow_id,
            Self::Register(record) => &record.workflow_id,
        }
    }
}
/// Recover pending replacements while the catalog lock is held.
pub(super) fn recover_all(
    registry: &Root,
    state: &Root,
    owner: &MutableRegistry,
) -> Result<(), MutableError> {
    let names = state.names_at("transactions")?;
    if names.is_empty() {
        super::retirement::preflight_namespace(state, &[])?;
        return Ok(());
    }
    let transactions = state.open_dir("transactions")?;
    private_directory(&transactions)?;
    private_directory(&state.open_dir("staging")?)?;
    private_directory(&state.open_dir("backups")?)?;
    let locks = state.open_dir("locks")?;
    let mut records = Vec::new();
    for name in names {
        let info = transactions.stat_at(&name)?.info;
        if info.kind != noko_fsafe::FileKind::Regular
            || info.uid != noko_fsafe::current_euid()
            || info.mode & 0o077 != 0
            || info.nlink != 1
        {
            return Err(MutableError::RecoveryRequired);
        }
        let raw = transactions.read_file(&name, 65536)?;
        let json: serde_json::Value = serde_json::from_slice(&raw)?;
        if json
            .get("record")
            .and_then(|v| v.get("operation"))
            .and_then(|v| v.as_str())
            == Some("register")
        {
            let record = super::registration::decode(&name, &raw, owner)?;
            if records
                .iter()
                .any(|existing: &PendingRecord| existing.workflow_id() == record.workflow_id)
            {
                return Err(MutableError::RecoveryRequired);
            }
            records.push(PendingRecord::Register(record));
            continue;
        }
        if json
            .get("record")
            .and_then(|value| value.get("operation"))
            .and_then(|value| value.as_str())
            == Some("delete")
        {
            let record = super::delete::decode(&name, &raw)?;
            if records
                .iter()
                .any(|existing: &PendingRecord| existing.workflow_id() == record.workflow_id)
            {
                return Err(MutableError::RecoveryRequired);
            }
            records.push(PendingRecord::Delete(record));
            continue;
        }
        let envelope: Envelope = serde_json::from_slice(&raw)?;
        if serde_json::to_vec(&envelope)? != raw {
            return Err(MutableError::RecoveryRequired);
        }
        let record = envelope.record;
        if name != format!("{}.json", record.id)
            || uuid::Uuid::parse_str(&record.id)
                .ok()
                .map(|v| v.to_string())
                != Some(record.id.clone())
            || super::validate_workflow_id(&record.workflow_id).is_err()
            || envelope.checksum != hex(&serde_json::to_vec(&record)?)
            || records
                .iter()
                .any(|existing: &PendingRecord| existing.workflow_id() == record.workflow_id)
        {
            return Err(MutableError::RecoveryRequired);
        }
        records.push(PendingRecord::Replace(record));
    }
    let proofs: Vec<_> = records
        .iter()
        .map(|record| match record {
            PendingRecord::Replace(r) => (r.id.as_str(), r.retirement.as_ref()),
            PendingRecord::Delete(r) => (r.id.as_str(), r.retirement.as_ref()),
            PendingRecord::Register(r) => (r.id.as_str(), r.retirement.as_ref()),
        })
        .collect();
    super::retirement::preflight_namespace(state, &proofs)?;
    records.sort_by_key(|record| owner.origin(record.workflow_id()));
    let activation = if records.iter().any(|record| {
        matches!(
            record,
            PendingRecord::Delete(_) | PendingRecord::Register(_)
        )
    }) {
        Some(super::delete::activation(owner, false)?)
    } else {
        None
    };
    let mut guards = Vec::new();
    for record in &records {
        let lock_name = format!(
            "{}.lock",
            hex(owner.origin(record.workflow_id()).as_bytes())
        );
        if !exists(&locks, &lock_name)? {
            return Err(MutableError::RecoveryRequired);
        }
        guards.push(lock(state, &format!("locks/{lock_name}"))?);
    }
    for record in &records {
        match record {
            PendingRecord::Replace(record) => {
                verify_history_binding(owner, state, record)?;
                observe(registry, state, record)?;
            }
            PendingRecord::Register(record) => super::registration::observe(
                registry,
                state,
                owner,
                activation.as_ref().ok_or(MutableError::RecoveryRequired)?,
                record,
            )?,
            PendingRecord::Delete(record) => super::delete::observe(
                registry,
                state,
                owner,
                activation.as_ref().ok_or(MutableError::RecoveryRequired)?,
                record,
            )?,
        }
    }
    // Older journals predate record-staging; create it only after preflight.
    ensure_layout(state)?;
    for record in &records {
        match record {
            PendingRecord::Replace(record) => {
                recover_one(registry, state, owner, record, &|_| Ok(()))?
            }
            PendingRecord::Register(record) => super::registration::recover(
                registry,
                state,
                owner,
                activation.as_ref().ok_or(MutableError::RecoveryRequired)?,
                record,
                &|_| Ok(()),
            )?,
            PendingRecord::Delete(record) => super::delete::recover(
                registry,
                state,
                owner,
                activation.as_ref().ok_or(MutableError::RecoveryRequired)?,
                record,
                &|_| Ok(()),
            )?,
        }
    }
    drop(guards);
    Ok(())
}
fn observe(
    registry: &Root,
    state: &Root,
    record: &Record,
) -> Result<RegistryRecovery, MutableError> {
    let source = match record.phase {
        MutableReplacePhase::CleanupRestored => "staging",
        MutableReplacePhase::CleanupPublished => "backups",
        _ => "",
    };
    super::retirement::observe(
        state,
        &record.id,
        source,
        record.retirement.as_ref(),
        !source.is_empty(),
    )?;
    let staging = state.open_dir("staging")?;
    let backups = state.open_dir("backups")?;
    let dest = exists(registry, &record.workflow_id)?;
    let stage = exists(&staging, &record.id)?;
    let backup = exists(&backups, &record.id)?;
    let live_digest = if dest {
        Some(transaction_digest(
            &registry.open_dir(&record.workflow_id)?,
        )?)
    } else {
        None
    };
    let stage_ok = !stage || transaction_digest(&staging.open_dir(&record.id)?)? == record.after;
    let backup_ok = !backup || transaction_digest(&backups.open_dir(&record.id)?)? == record.before;
    let replacement = live_digest.as_deref() == Some(record.after.as_str()) && !stage;
    let live_ok = !dest || live_digest.as_deref() == Some(record.before.as_str()) || replacement;
    let before_live = live_digest.as_deref() == Some(record.before.as_str());
    let reachable = match record.phase {
        MutableReplacePhase::Prepared => stage && dest && before_live && !backup,
        MutableReplacePhase::MovingOriginal => {
            stage && ((dest && before_live && !backup) || (!dest && backup))
        }
        MutableReplacePhase::OriginalBackedUp => stage && !dest && backup,
        MutableReplacePhase::PublishingReplacement => {
            (stage && !dest && backup) || (!stage && replacement && backup)
        }
        MutableReplacePhase::ReplacementPublished => !stage && replacement && backup,
        MutableReplacePhase::CleanupRestored => dest && before_live && !backup,
        MutableReplacePhase::CleanupPublished => dest && replacement && !stage,
        MutableReplacePhase::RetirementPrepared
        | MutableReplacePhase::RetirementRenamed
        | MutableReplacePhase::RetirementRemoved => false,
    };
    if matches!(
        record.phase,
        MutableReplacePhase::CleanupRestored | MutableReplacePhase::CleanupPublished
    ) {
        return if reachable && stage_ok && backup_ok && live_ok {
            Ok(RegistryRecovery::Finish)
        } else {
            Err(MutableError::RecoveryRequired)
        };
    }
    let matches = reachable && stage_ok && backup_ok && live_ok && (stage || replacement);
    let action = decide_mutable_recovery(
        record
            .phase
            .decision()
            .ok_or(MutableError::RecoveryRequired)?,
        matches,
        true,
        dest,
        backup,
        replacement,
    );
    if action == RegistryRecovery::Ambiguous {
        return Err(MutableError::RecoveryRequired);
    }
    Ok(action)
}
fn recover_one(
    registry: &Root,
    state: &Root,
    owner: &MutableRegistry,
    record: &Record,
    hook: &impl Fn(MutableReplacePhase) -> Result<(), MutableError>,
) -> Result<(), MutableError> {
    let action = observe(registry, state, record)?;
    verify_history_binding(owner, state, record)?;
    if record.history
        && action == RegistryRecovery::Finish
        && record.phase != MutableReplacePhase::CleanupRestored
    {
        super::history::capture(
            (&owner.history_home, owner.clock.as_ref()),
            &owner.directory,
            registry,
            state,
            &record.workflow_id,
            &record.id,
            false,
        )?;
        verify_history_binding(owner, state, record)?;
    }
    if action == RegistryRecovery::Restore {
        let mut restoring = record.clone();
        restoring.phase = MutableReplacePhase::MovingOriginal;
        persist(state, &restoring)?;
        registry.rename_exclusive(
            &format!(".registry-state/backups/{}", record.id),
            &record.workflow_id,
        )?;
        sync(registry, state)?;
    }
    let mut terminal = record.clone();
    if !matches!(
        record.phase,
        MutableReplacePhase::CleanupRestored | MutableReplacePhase::CleanupPublished
    ) {
        terminal.phase = if action == RegistryRecovery::Finish {
            MutableReplacePhase::CleanupPublished
        } else {
            MutableReplacePhase::CleanupRestored
        };
        persist(state, &terminal)?;
    }
    let source = if terminal.phase == MutableReplacePhase::CleanupPublished {
        "backups"
    } else {
        "staging"
    };
    if terminal.retirement.is_none() {
        terminal.retirement = super::retirement::proof(state, &terminal.id, source)?;
        if terminal.retirement.is_some() {
            persist(state, &terminal)?;
            hook(MutableReplacePhase::RetirementPrepared)?;
        }
    }
    if let Some(proof) = &terminal.retirement {
        super::retirement::remove(state, &terminal.id, source, proof, || {
            hook(MutableReplacePhase::RetirementRenamed)
        })?;
        hook(MutableReplacePhase::RetirementRemoved)?;
    }
    sync(registry, state)?;
    state.unlink_at(&format!("transactions/{}.json", record.id))?;
    state
        .open_dir("transactions")?
        .sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}
