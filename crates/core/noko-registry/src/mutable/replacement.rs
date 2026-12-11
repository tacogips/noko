//! Durable mutable replacement and fail-closed recovery.
mod recovery;
mod riela;
#[cfg(test)]
mod tests;
use super::store::{CatalogSession, MutableError, MutableRegistry, Shared, hex, lock, tree_digest};
use crate::bundle::resolved::{BundleError, BundleSource, load_pinned_bundle};
use noko_dirtxn::dirtxn::{MutablePhase, RegistryRecovery, decide_mutable_recovery};
use noko_fsafe::{Identity, Root, SyncMode};
use noko_workflow::model::WorkflowId;
pub(super) use recovery::recover_all;
use recovery::recover_one;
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
    /// Hook after the replacement rename has been synced.
    ReplacementRenamed,
    /// Receipt durably published before terminal journal phase.
    ReceiptPublished,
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
            Self::ReplacementRenamed
            | Self::ReceiptPublished
            | Self::CleanupRestored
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    operation: Option<super::PinOperation>,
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
    for name in [
        "staging",
        "backups",
        "record-staging",
        "retirement",
        "receipts",
    ] {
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
        operation: Option<&'a super::PinOperation>,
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

type PublicationFence<'a> = dyn Fn(&str, &super::PinOperation) -> Result<(), MutableError> + 'a;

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
                operation: None,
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
                operation: None,
            },
            active,
            &|_| Ok(()),
            None,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn update_pinned_definition_locked(
        &self,
        session: &CatalogSession<'_>,
        (workflow_id, identity, expected, require_active): (&str, Identity, &str, bool),
        active: &impl Fn(&str) -> bool,
        transform: &impl Fn(&[u8], &Root) -> Result<Vec<u8>, MutableError>,
        operation: &super::PinOperation,
        fence: &dyn Fn(&str, &super::PinOperation) -> Result<(), MutableError>,
        hook: &impl Fn(MutableReplacePhase) -> Result<(), MutableError>,
    ) -> Result<String, MutableError> {
        super::pin_receipt::validate(operation)?;
        self.replace_inner_locked(
            session,
            workflow_id,
            Change::Definition {
                expected,
                target: Some((identity, require_active)),
                transform,
                operation: Some(operation),
            },
            active,
            hook,
            Some(fence),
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
        self.replace_inner_locked(&session, workflow_id, change, active, hook, None)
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
            None,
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
            None,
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
        fence: Option<&PublicationFence<'_>>,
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
            if noko_workflow::inherit::riela::is_derived(&definition) {
                return Err(MutableError::DerivedUnsupported);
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
        let operation = match &change {
            Change::Definition { operation, .. } => *operation,
            _ => None,
        };
        if operation.is_some_and(|op| op.new_revision != revision) {
            remove_dir(state, &staging)?;
            return Err(MutableError::OperationConflict);
        }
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
            operation: operation.cloned(),
        };
        persist(state, &record)?;
        hook(MutableReplacePhase::Prepared)?;
        if let (Some(fence), Some(operation)) = (fence, operation)
            && fence(&record.id, operation).is_err()
        {
            recover_one(registry, state, self, &record, &|_| Ok(()))?;
            return Err(MutableError::OperationConflict);
        }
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
        hook(MutableReplacePhase::ReplacementRenamed)?;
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
