//! Journaled deletion of mutable workflows.
use super::{
    registration::OriginGuard,
    replacement,
    store::{CatalogSession, MutableError, MutableRegistry, hex},
};
use crate::{
    activation::{ActivationRecord, ActivationStore, OriginId},
    reglock::Held,
};
use noko_dirtxn::dirtxn::{MutablePhase, RegistryRecovery, decide_mutable_deletion_recovery};
use noko_flock::LockRegistry;
use noko_fsafe::{FsafeError, Identity, Root, SyncMode};
use serde::{Deserialize, Serialize};

/// Durable and interruption boundaries for mutable deletion.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub enum MutableDeletePhase {
    Prepared,
    MovingOriginal,
    OriginalBackedUp,
    ReplacementPublished,
    /// The activation entry was removed but the commit record is not yet durable.
    ActivationRemoval,
    ActivationRemoved,
    CleanupRestored,
    CleanupDeleted,
    /// Hook boundary after durable retirement proof.
    RetirementPrepared,
    /// Hook boundary after retirement rename and sync.
    RetirementRenamed,
    /// Hook boundary after retirement removal and sync.
    RetirementRemoved,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Record {
    operation: String,
    pub(super) id: String,
    pub(super) workflow_id: String,
    phase: MutableDeletePhase,
    before: String,
    history_home: String,
    history_dev: u64,
    history_ino: u64,
    history_binding: Option<super::history::HistoryBinding>,
    prior_activation: Option<ActivationRecord>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) retirement: Option<super::retirement::Proof>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Envelope {
    record: Record,
    checksum: String,
}

pub(super) fn decode(name: &str, raw: &[u8]) -> Result<Record, MutableError> {
    let envelope: Envelope = serde_json::from_slice(raw)?;
    let record = envelope.record;
    if serde_json::to_vec(&Envelope {
        record: record.clone(),
        checksum: envelope.checksum.clone(),
    })? != raw
        || envelope.checksum != hex(&serde_json::to_vec(&record)?)
        || record.operation != "delete"
        || name != format!("{}.json", record.id)
        || uuid::Uuid::parse_str(&record.id)
            .ok()
            .map(|v| v.to_string())
            != Some(record.id.clone())
        || super::validate_workflow_id(&record.workflow_id).is_err()
        || !matches!(record.before.len(), 64)
        || !record
            .before
            .bytes()
            .all(|v| v.is_ascii_digit() || (b'a'..=b'f').contains(&v))
        || record.history_binding.is_none()
        || record.phase == MutableDeletePhase::ActivationRemoval
    {
        return Err(MutableError::RecoveryRequired);
    }
    Ok(record)
}
fn persist(state: &Root, record: &Record) -> Result<(), MutableError> {
    let envelope = Envelope {
        record: record.clone(),
        checksum: hex(&serde_json::to_vec(record)?),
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
/// Activation lock must be taken after the catalog lock and before origin locks.
pub(crate) struct ActivationGuard {
    pub(super) directory: std::path::PathBuf,
    pub(super) state_identity: noko_fsafe::Identity,
    store: ActivationStore,
    held: Held,
}
impl ActivationGuard {
    pub(crate) fn is_active(&self, origin: &OriginId) -> Result<bool, MutableError> {
        Ok(get(self, origin)?.is_none())
    }
}

pub(super) fn activation(
    owner: &MutableRegistry,
    create: bool,
) -> Result<ActivationGuard, MutableError> {
    let home = owner.directory.parent().ok_or(MutableError::Invalid)?;
    let parent = Root::open(home, true, None)?;
    if !replacement::exists(&parent, "workflow-state")? {
        if !create {
            return Err(MutableError::RecoveryRequired);
        }
        parent.mkdir_at("workflow-state", 0o700)?;
        parent.sync_dir(SyncMode::StandardFsync)?;
    }
    let state = parent.open_dir("workflow-state")?;
    replacement::private_directory(&state)?;
    let state_identity = state.identity();
    let store = ActivationStore::from_pinned(home.join("workflow-state"), state)
        .map_err(|_| MutableError::RecoveryRequired)?;
    let mut held = Held::new();
    held.acquire_activation(&LockRegistry::new(), &store.lock_path())
        .map_err(|_| MutableError::WouldBlock)?;
    Ok(ActivationGuard {
        directory: owner.directory.clone(),
        state_identity,
        store,
        held,
    })
}
pub(super) fn get(
    activation: &ActivationGuard,
    origin: &OriginId,
) -> Result<Option<ActivationRecord>, MutableError> {
    activation
        .store
        .record(&activation.held, origin)
        .map_err(|_| MutableError::RecoveryRequired)
}
pub(super) fn validate_activation_updates(
    activation: &ActivationGuard,
    updates: &[(OriginId, Option<ActivationRecord>)],
) -> Result<(), crate::activation::ActivationError> {
    activation.store.validate_updates(&activation.held, updates)
}

pub(super) fn set(
    activation: &ActivationGuard,
    origin: OriginId,
    value: Option<ActivationRecord>,
) -> Result<(), MutableError> {
    activation
        .store
        .set(&activation.held, origin, value)
        .map_err(|_| MutableError::RecoveryRequired)
}
fn origin(owner: &MutableRegistry, record: &Record) -> OriginId {
    OriginId(owner.origin(&record.workflow_id))
}

fn validate_history(
    owner: &MutableRegistry,
    state: &Root,
    record: &Record,
) -> Result<(), MutableError> {
    let history = Root::open(&owner.history_home, true, None)?;
    if owner.history_home.to_str() != Some(record.history_home.as_str())
        || history.identity().dev != record.history_dev
        || history.identity().ino != record.history_ino
    {
        return Err(MutableError::RecoveryRequired);
    }
    let binding = super::history::selected_binding(
        &owner.history_home,
        &owner.directory,
        state,
        &record.workflow_id,
    )
    .map_err(|_| MutableError::RecoveryRequired)?;
    if record.history_binding.as_ref() != Some(&binding) {
        return Err(MutableError::RecoveryRequired);
    }
    Ok(())
}

pub(super) fn observe(
    registry: &Root,
    state: &Root,
    owner: &MutableRegistry,
    activation: &ActivationGuard,
    record: &Record,
) -> Result<(), MutableError> {
    validate_history(owner, state, record)?;
    super::retirement::observe(
        state,
        &record.id,
        "backups",
        record.retirement.as_ref(),
        record.phase == MutableDeletePhase::CleanupDeleted,
    )?;
    let backup_root = state.open_dir("backups")?;
    if replacement::exists(&state.open_dir("staging")?, &record.id)? {
        return Err(MutableError::RecoveryRequired);
    }
    let live = replacement::exists(registry, &record.workflow_id)?;
    let backup = replacement::exists(&backup_root, &record.id)?;
    let live_ok = !live
        || replacement::transaction_digest(&registry.open_dir(&record.workflow_id)?)?
            == record.before;
    let backup_ok = !backup
        || replacement::transaction_digest(&backup_root.open_dir(&record.id)?)? == record.before;
    let current = get(activation, &origin(owner, record))?;
    let prior_or_removed = current == record.prior_activation || current.is_none();
    let valid = match record.phase {
        MutableDeletePhase::Prepared => live && !backup && current == record.prior_activation,
        MutableDeletePhase::MovingOriginal => {
            (live != backup) && current == record.prior_activation
        }
        MutableDeletePhase::OriginalBackedUp => {
            !live && backup && current == record.prior_activation
        }
        MutableDeletePhase::ReplacementPublished => !live && backup && prior_or_removed,
        MutableDeletePhase::ActivationRemoved => !live && backup && current.is_none(),
        MutableDeletePhase::CleanupRestored => {
            live && !backup && current == record.prior_activation
        }
        MutableDeletePhase::CleanupDeleted => !live && current.is_none(),
        MutableDeletePhase::ActivationRemoval
        | MutableDeletePhase::RetirementPrepared
        | MutableDeletePhase::RetirementRenamed
        | MutableDeletePhase::RetirementRemoved => false,
    };
    let phase = match record.phase {
        MutableDeletePhase::Prepared => Some(MutablePhase::Prepared),
        MutableDeletePhase::MovingOriginal => Some(MutablePhase::MovingOriginal),
        MutableDeletePhase::OriginalBackedUp => Some(MutablePhase::OriginalBackedUp),
        MutableDeletePhase::ReplacementPublished | MutableDeletePhase::ActivationRemoved => {
            Some(MutablePhase::ReplacementPublished)
        }
        MutableDeletePhase::ActivationRemoval
        | MutableDeletePhase::CleanupRestored
        | MutableDeletePhase::CleanupDeleted
        | MutableDeletePhase::RetirementPrepared
        | MutableDeletePhase::RetirementRenamed
        | MutableDeletePhase::RetirementRemoved => None,
    };
    let decision_ok = phase.is_none_or(|phase| {
        decide_mutable_deletion_recovery(
            phase,
            valid && live_ok && backup_ok,
            live,
            backup,
            record.phase == MutableDeletePhase::ActivationRemoved,
        ) != RegistryRecovery::Ambiguous
    });
    if valid && live_ok && backup_ok && decision_ok {
        Ok(())
    } else {
        Err(MutableError::RecoveryRequired)
    }
}
pub(super) fn recover(
    registry: &Root,
    state: &Root,
    owner: &MutableRegistry,
    activation: &ActivationGuard,
    record: &Record,
    hook: &impl Fn(MutableDeletePhase) -> Result<(), MutableError>,
) -> Result<(), MutableError> {
    observe(registry, state, owner, activation, record)?;
    let backups = state.open_dir("backups")?;
    let committed = matches!(
        record.phase,
        MutableDeletePhase::ActivationRemoved | MutableDeletePhase::CleanupDeleted
    );
    if !committed && record.phase != MutableDeletePhase::CleanupRestored {
        let mut rollback = record.clone();
        rollback.phase = MutableDeletePhase::ReplacementPublished;
        if replacement::exists(&backups, &record.id)? {
            // MovingOriginal allows recovery on either side of the rename.
            rollback.phase = MutableDeletePhase::MovingOriginal;
            set(
                activation,
                origin(owner, record),
                record.prior_activation.clone(),
            )?;
            persist(state, &rollback)?;
            registry.rename_exclusive(
                &format!(".registry-state/backups/{}", record.id),
                &record.workflow_id,
            )?;
            replacement::sync(registry, state)?;
        } else {
            set(
                activation,
                origin(owner, record),
                record.prior_activation.clone(),
            )?;
        }
    }
    let mut terminal = record.clone();
    if !matches!(
        record.phase,
        MutableDeletePhase::CleanupRestored | MutableDeletePhase::CleanupDeleted
    ) {
        terminal.phase = if committed {
            MutableDeletePhase::CleanupDeleted
        } else {
            MutableDeletePhase::CleanupRestored
        };
        persist(state, &terminal)?;
    }
    validate_history(owner, state, &terminal)?;
    if terminal.phase == MutableDeletePhase::CleanupDeleted {
        if terminal.retirement.is_none() {
            terminal.retirement = super::retirement::proof(state, &terminal.id, "backups")?;
            if terminal.retirement.is_some() {
                persist(state, &terminal)?;
                hook(MutableDeletePhase::RetirementPrepared)?;
            }
        }
        if let Some(proof) = &terminal.retirement {
            super::retirement::remove(state, &terminal.id, "backups", proof, || {
                hook(MutableDeletePhase::RetirementRenamed)
            })?;
            hook(MutableDeletePhase::RetirementRemoved)?;
        }
    }
    replacement::sync(registry, state)?;
    state.unlink_at(&format!("transactions/{}.json", record.id))?;
    state
        .open_dir("transactions")?
        .sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}
impl MutableRegistry {
    /// Delete a workflow, retaining a pre-delete history snapshot.
    pub fn delete(&self, workflow_id: &str) -> Result<(), MutableError> {
        self.delete_with_hook(workflow_id, &|_| Ok(()))
    }
    /// Delete with hooks at durable and activation-removal interruption boundaries.
    pub fn delete_with_hook(
        &self,
        workflow_id: &str,
        hook: &impl Fn(MutableDeletePhase) -> Result<(), MutableError>,
    ) -> Result<(), MutableError> {
        super::validate_workflow_id(workflow_id).map_err(|_| MutableError::Invalid)?;
        let session = self.catalog_session_for_delete()?;
        let activation = session.activation_guard()?;
        let origin = session.lock_origin(&activation, workflow_id)?;
        self.delete_locked(&session, &activation, &origin, (workflow_id, None), hook)
    }

    pub(crate) fn delete_configured_locked(
        &self,
        session: &CatalogSession<'_>,
        (workflow_id, identity, expected, require_active): (&str, Identity, &str, bool),
    ) -> Result<(), MutableError> {
        let activation = session.activation_guard()?;
        let origin = session.lock_origin(&activation, workflow_id)?;
        if require_active && get(&activation, &OriginId(self.origin(workflow_id)))?.is_some() {
            return Err(MutableError::RegistryConflict);
        }
        self.delete_locked(
            session,
            &activation,
            &origin,
            (workflow_id, Some((identity, expected))),
            &|_| Ok(()),
        )
    }

    pub(crate) fn set_configured_activation_locked(
        &self,
        session: &CatalogSession<'_>,
        (workflow_id, identity, expected): (&str, Identity, &str),
        expected_active: bool,
        new_state: Option<ActivationRecord>,
    ) -> Result<(), MutableError> {
        if !std::ptr::eq(self, session.owner) {
            return Err(MutableError::Invalid);
        }
        let activation = session.activation_guard()?;
        let _origin = session.lock_origin(&activation, workflow_id)?;
        let origin = OriginId(self.origin(workflow_id));
        if get(&activation, &origin)?.is_none() != expected_active {
            return Err(MutableError::RegistryConflict);
        }
        guarded_definition(&session.registry, workflow_id, (identity, expected))?;
        set(&activation, origin, new_state)
    }

    fn delete_locked(
        &self,
        session: &CatalogSession<'_>,
        activation: &ActivationGuard,
        origin: &OriginGuard<'_, '_>,
        (workflow_id, target): (&str, Option<(Identity, &str)>),
        hook: &impl Fn(MutableDeletePhase) -> Result<(), MutableError>,
    ) -> Result<(), MutableError> {
        if !std::ptr::eq(self, session.owner)
            || activation.directory != self.directory
            || !origin.matches(session, activation, &self.origin(workflow_id))
        {
            return Err(MutableError::Invalid);
        }
        super::validate_workflow_id(workflow_id).map_err(|_| MutableError::Invalid)?;
        let registry = &session.registry;
        let state = &session.state;
        let current = match target {
            Some(expected) => guarded_definition(registry, workflow_id, expected)?,
            None if replacement::exists(registry, workflow_id)? => {
                registry.open_dir(workflow_id)?
            }
            None => return Err(MutableError::Invalid),
        };
        replacement::ensure_layout(state)?;
        let id = uuid::Uuid::new_v4().to_string();
        let history = Root::open(&self.history_home, true, None)?;
        let history_identity = history.identity();
        let mut record = Record {
            operation: "delete".into(),
            id,
            workflow_id: workflow_id.into(),
            phase: MutableDeletePhase::Prepared,
            before: replacement::transaction_digest(&current)?,
            history_home: self
                .history_home
                .to_str()
                .ok_or(MutableError::Invalid)?
                .to_owned(),
            history_dev: history_identity.dev,
            history_ino: history_identity.ino,
            history_binding: None,
            prior_activation: get(activation, &OriginId(self.origin(workflow_id)))?,
            retirement: None,
        };
        super::history::capture(
            (&self.history_home, self.clock.as_ref()),
            &self.directory,
            registry,
            state,
            workflow_id,
            &record.id,
            true,
        )?;
        record.history_binding = Some(super::history::selected_binding(
            &self.history_home,
            &self.directory,
            state,
            workflow_id,
        )?);
        let current = match target {
            Some(expected) => guarded_definition(registry, workflow_id, expected)?,
            None => registry.open_dir(workflow_id)?,
        };
        if replacement::transaction_digest(&current)? != record.before {
            return Err(MutableError::RecoveryRequired);
        }
        persist(state, &record)?;
        hook(record.phase)?;
        observe(registry, state, self, activation, &record)?;
        record.phase = MutableDeletePhase::MovingOriginal;
        persist(state, &record)?;
        hook(record.phase)?;
        observe(registry, state, self, activation, &record)?;
        registry.rename_exclusive(
            workflow_id,
            &format!(".registry-state/backups/{}", record.id),
        )?;
        replacement::sync(registry, state)?;
        record.phase = MutableDeletePhase::OriginalBackedUp;
        persist(state, &record)?;
        hook(record.phase)?;
        record.phase = MutableDeletePhase::ReplacementPublished;
        persist(state, &record)?;
        hook(record.phase)?;
        observe(registry, state, self, activation, &record)?;
        set(activation, OriginId(self.origin(workflow_id)), None)?;
        hook(MutableDeletePhase::ActivationRemoval)?;
        observe(registry, state, self, activation, &record)?;
        record.phase = MutableDeletePhase::ActivationRemoved;
        persist(state, &record)?;
        hook(record.phase)?;
        recover(registry, state, self, activation, &record, hook)
    }
}

fn guarded_definition(
    registry: &Root,
    workflow_id: &str,
    (identity, expected): (Identity, &str),
) -> Result<Root, MutableError> {
    let live = match registry.open_dir(workflow_id) {
        Ok(live) => live,
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            return Err(MutableError::RegistryConflict);
        }
        Err(error) => return Err(error.into()),
    };
    if live.identity() != identity {
        return Err(MutableError::RegistryConflict);
    }
    replacement::require_revision(&live, expected)?;
    if registry.open_dir(workflow_id)?.identity() != identity {
        return Err(MutableError::RegistryConflict);
    }
    Ok(live)
}

impl CatalogSession<'_> {
    pub(crate) fn activation_guard(&self) -> Result<ActivationGuard, MutableError> {
        activation(self.owner, true)
    }
}
