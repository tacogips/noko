//! First publication of a mutable workflow, with authenticated restart evidence.
use super::{
    delete, replacement, retirement,
    store::{CatalogSession, MutableError, MutableRegistry, Shared, hex, lock},
};
use crate::{
    activation::{ActivationRecord, OriginId},
    bundle::resolved::{BundleError, BundleSource, load_pinned_bundle},
};
use noko_fsafe::{Root, SyncMode};
use noko_workflow::model::WorkflowId;
use serde::{Deserialize, Serialize};
use std::path::Path;

/// Durable registration boundaries and cleanup interruption hooks.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub enum MutableRegistrationPhase {
    Staging,
    StageCopied,
    Prepared,
    Publishing,
    Renamed,
    Published,
    ActivationApplied,
    Cleanup,
    RetirementPrepared,
    RetirementRenamed,
    RetirementRemoved,
}

/// The identity and raw definition revision of a newly registered workflow.
#[derive(Debug, Serialize)]
pub struct MutableRegistration {
    pub workflow_id: WorkflowId,
    pub origin_id: String,
    #[serde(skip)]
    pub definition_revision: String,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Record {
    operation: String,
    pub(super) id: String,
    pub(super) workflow_id: String,
    origin_id: String,
    digest: String,
    revision: String,
    prior_activation: Option<ActivationRecord>,
    requested_activation: Option<ActivationRecord>,
    phase: MutableRegistrationPhase,
    pub(super) retirement: Option<retirement::Proof>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    history_home: Option<replacement::HistoryHome>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    history_binding: Option<super::history::HistoryBinding>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Envelope {
    record: Record,
    checksum: String,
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
pub(super) fn decode(
    name: &str,
    raw: &[u8],
    owner: &MutableRegistry,
) -> Result<Record, MutableError> {
    let envelope: Envelope = serde_json::from_slice(raw)?;
    let record = &envelope.record;
    let valid_digest = |s: &str| {
        s.len() == 64
            && s.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    };
    if serde_json::to_vec(&envelope)? != raw
        || envelope.checksum != hex(&serde_json::to_vec(record)?)
        || record.operation != "register"
        || name != format!("{}.json", record.id)
        || uuid::Uuid::parse_str(&record.id)
            .ok()
            .map(|v| v.to_string())
            != Some(record.id.clone())
        || super::validate_workflow_id(&record.workflow_id).is_err()
        || record.origin_id != owner.origin(&record.workflow_id)
        || !(valid_digest(&record.digest) && valid_digest(&record.revision)
            || record.digest.is_empty()
                && record.revision.is_empty()
                && matches!(
                    record.phase,
                    MutableRegistrationPhase::Staging | MutableRegistrationPhase::Cleanup
                ))
        || matches!(
            record.phase,
            MutableRegistrationPhase::Renamed
                | MutableRegistrationPhase::StageCopied
                | MutableRegistrationPhase::RetirementPrepared
                | MutableRegistrationPhase::RetirementRenamed
                | MutableRegistrationPhase::RetirementRemoved
        )
    {
        return Err(MutableError::RecoveryRequired);
    }
    Ok(envelope.record)
}
pub(super) fn observe(
    registry: &Root,
    state: &Root,
    owner: &MutableRegistry,
    activation: &delete::ActivationGuard,
    record: &Record,
) -> Result<(), MutableError> {
    let stage = state.open_dir("staging")?;
    let staged = replacement::exists(&stage, &record.id)?;
    let live = replacement::exists(registry, &record.workflow_id)?;
    let terminal = record.phase == MutableRegistrationPhase::Cleanup;
    retirement::observe(
        state,
        &record.id,
        "staging",
        record.retirement.as_ref(),
        terminal,
    )?;
    if replacement::exists(&state.open_dir("backups")?, &record.id)? {
        return Err(MutableError::RecoveryRequired);
    }
    for (present, root, name) in [
        (staged, &stage, record.id.as_str()),
        (live, registry, record.workflow_id.as_str()),
    ] {
        if present && !record.digest.is_empty() {
            let dir = root.open_dir(name)?;
            if replacement::transaction_digest(&dir)? != record.digest
                || hex(&dir.read_file("workflow.json", 512 * 1024)?) != record.revision
            {
                return Err(MutableError::RecoveryRequired);
            }
        }
    }
    let current = delete::get(activation, &OriginId(owner.origin(&record.workflow_id)))?;
    let valid = match record.phase {
        MutableRegistrationPhase::Staging => !live && current == record.prior_activation,
        MutableRegistrationPhase::Prepared => staged && !live && current == record.prior_activation,
        MutableRegistrationPhase::Publishing => {
            (staged != live) && current == record.prior_activation
        }
        MutableRegistrationPhase::Published => {
            !staged
                && live
                && (current == record.prior_activation || current == record.requested_activation)
        }
        MutableRegistrationPhase::ActivationApplied => {
            !staged && live && current == record.requested_activation
        }
        MutableRegistrationPhase::Cleanup => !live && current == record.prior_activation,
        _ => false,
    };
    if !valid {
        return Err(MutableError::RecoveryRequired);
    }
    Ok(())
}
pub(super) fn recover(
    registry: &Root,
    state: &Root,
    owner: &MutableRegistry,
    activation: &delete::ActivationGuard,
    original: &Record,
    hook: &impl Fn(MutableRegistrationPhase) -> Result<(), MutableError>,
) -> Result<(), MutableError> {
    observe(registry, state, owner, activation, original)?;
    let live = replacement::exists(registry, &original.workflow_id)?;
    let mut record = original.clone();
    if live {
        if record.phase == MutableRegistrationPhase::Publishing {
            replacement::sync(registry, state)?;
            record.phase = MutableRegistrationPhase::Published;
            persist(state, &record)?;
        }
        if let Some(home) = &record.history_home {
            replacement::verify_history_home(owner, home)?;
            if let Some(binding) = &record.history_binding
                && &super::history::selected_binding(
                    &owner.history_home,
                    &owner.directory,
                    state,
                    &record.workflow_id,
                )? != binding
            {
                return Err(MutableError::RecoveryRequired);
            }
            super::history::capture(
                (&owner.history_home, owner.clock.as_ref()),
                &owner.directory,
                registry,
                state,
                &record.workflow_id,
                &record.id,
                false,
            )?;
            replacement::verify_history_home(owner, home)?;
            let binding = super::history::selected_binding(
                &owner.history_home,
                &owner.directory,
                state,
                &record.workflow_id,
            )?;
            if record
                .history_binding
                .as_ref()
                .is_some_and(|old| old != &binding)
            {
                return Err(MutableError::RecoveryRequired);
            }
            record.history_binding = Some(binding);
            persist(state, &record)?;
        }
        delete::set(
            activation,
            OriginId(record.origin_id.clone()),
            record.requested_activation.clone(),
        )?;
        record.phase = MutableRegistrationPhase::ActivationApplied;
        persist(state, &record)?;
    } else {
        record.phase = MutableRegistrationPhase::Cleanup;
        persist(state, &record)?;
        if record.retirement.is_none() {
            record.retirement = retirement::proof(state, &record.id, "staging")?;
            if record.retirement.is_some() {
                persist(state, &record)?;
                hook(MutableRegistrationPhase::RetirementPrepared)?;
            }
        }
        if let Some(proof) = &record.retirement {
            retirement::remove(state, &record.id, "staging", proof, || {
                hook(MutableRegistrationPhase::RetirementRenamed)
            })?;
            hook(MutableRegistrationPhase::RetirementRemoved)?;
        }
    }
    replacement::sync(registry, state)?;
    state.unlink_at(&format!("transactions/{}.json", record.id))?;
    state
        .open_dir("transactions")?
        .sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}
/// An origin lock bound to the catalog session that acquired it.
pub(crate) struct OriginGuard<'s, 'owner> {
    session: &'s CatalogSession<'owner>,
    activation: &'s delete::ActivationGuard,
    origin_id: String,
    _lock: noko_flock::LockFile,
}

impl OriginGuard<'_, '_> {
    pub(super) fn matches(
        &self,
        session: &CatalogSession<'_>,
        activation: &delete::ActivationGuard,
        origin_id: &str,
    ) -> bool {
        std::ptr::eq(session, self.session)
            && std::ptr::eq(activation, self.activation)
            && self.origin_id == origin_id
    }
}

impl<'owner> CatalogSession<'owner> {
    pub(crate) fn lock_origin<'s>(
        &'s self,
        activation: &'s delete::ActivationGuard,
        workflow_id: &str,
    ) -> Result<OriginGuard<'s, 'owner>, MutableError> {
        if activation.directory != self.owner.directory {
            return Err(MutableError::Invalid);
        }
        super::validate_workflow_id(workflow_id).map_err(|_| MutableError::Invalid)?;
        let origin_id = self.owner.origin(workflow_id);
        let lock = lock(
            &self.state,
            &format!("locks/{}.lock", hex(origin_id.as_bytes())),
        )?;
        Ok(OriginGuard {
            session: self,
            activation,
            origin_id,
            _lock: lock,
        })
    }
}

/// Validate the exact staged bundle and its references in the live registry context.
pub(super) fn validate_stage<T>(
    session: &CatalogSession<'_>,
    stage_root: &Root,
    staging: &str,
    workflow_id: &str,
    active: &impl Fn(&str) -> bool,
    retiring: &[&str],
    check_candidate: impl FnOnce(&Root, &Root) -> Result<T, MutableError>,
) -> Result<(String, String, T), MutableError> {
    let registry = &session.registry;
    stage_root.sync_tree(staging, SyncMode::StandardFsync)?;
    stage_root
        .open_dir("staging")?
        .sync_dir(SyncMode::StandardFsync)?;
    let staged = stage_root.open_dir(staging)?;
    let bytes = staged.read_file("workflow.json", 512 * 1024)?;
    if noko_workflow::inherit::riela::is_derived(&bytes) {
        return Err(MutableError::DerivedUnsupported);
    }
    noko_workflow::validate::validate_authored_bytes(&bytes).map_err(|_| MutableError::Invalid)?;
    let digest = replacement::transaction_digest(&staged)?;
    let detached = session.owner.capture(registry)?;
    let candidate = (|| -> Result<T, MutableError> {
        let capture = detached.root().open_dir("capture")?;
        stage_root.copy_tree(staging, &capture, workflow_id)?;
        let candidate = check_candidate(&capture, &capture.open_dir(workflow_id)?)?;
        validate_survivors(&capture, workflow_id, active, retiring)?;
        Ok(candidate)
    })();
    detached.close()?;
    let candidate = candidate?;
    if replacement::exists(registry, workflow_id)?
        || replacement::transaction_digest(&stage_root.open_dir(staging)?)? != digest
        || Root::open(&session.owner.directory, true, None)?.identity() != registry.identity()
    {
        return Err(MutableError::RegistryConflict);
    }
    Ok((digest, hex(&bytes), candidate))
}

fn validate_survivors(
    capture: &Root,
    workflow_id: &str,
    active: &impl Fn(&str) -> bool,
    retiring: &[&str],
) -> Result<(), MutableError> {
    for id in retiring {
        if replacement::exists(capture, id)? {
            capture.remove_sealed_tree(id)?;
        }
    }
    let shared = Shared {
        root: capture,
        active,
    };
    let source = BundleSource::pinned(capture, workflow_id).map_err(BundleError::from)?;
    let expected = WorkflowId::new(workflow_id).map_err(|_| MutableError::Invalid)?;
    load_pinned_bundle(source, Some(&expected), 16 * 1024 * 1024, &shared, |id| {
        BundleSource::pinned(capture, id.as_str()).map_err(BundleError::from)
    })?;
    Ok(())
}

/// Validate the currently surviving inheritance and shared nodes for a replacement.
pub(super) fn validate_current_survivors(
    session: &CatalogSession<'_>,
    workflow_id: &str,
    staged: Option<&Root>,
    active: &impl Fn(&str) -> bool,
    retiring: &[&str],
) -> Result<(), MutableError> {
    let detached = session.owner.capture(&session.registry)?;
    let result = (|| {
        let capture = detached.root().open_dir("capture")?;
        if let Some(staged) = staged {
            staged.copy_tree("", &capture, workflow_id)?;
        }
        validate_survivors(&capture, workflow_id, active, retiring)
    })();
    detached.close()?;
    result
}

impl MutableRegistry {
    /// Register a new workflow, never replacing an existing destination.
    pub fn register(
        &self,
        workflow_id: &str,
        source: &Path,
        activation: Option<ActivationRecord>,
        active: &impl Fn(&str) -> bool,
    ) -> Result<MutableRegistration, MutableError> {
        self.register_with_hook(workflow_id, source, activation, active, &|_| Ok(()))
    }
    /// Register with hooks at durable interruption boundaries.
    pub fn register_with_hook(
        &self,
        workflow_id: &str,
        source: &Path,
        activation: Option<ActivationRecord>,
        active: &impl Fn(&str) -> bool,
        hook: &impl Fn(MutableRegistrationPhase) -> Result<(), MutableError>,
    ) -> Result<MutableRegistration, MutableError> {
        super::validate_workflow_id(workflow_id).map_err(|_| MutableError::Invalid)?;
        let session = self.catalog_session()?;
        let guard = session.activation_guard()?;
        let origin = session.lock_origin(&guard, workflow_id)?;
        self.register_locked(
            (&session, &guard, &origin),
            workflow_id,
            source,
            activation,
            active,
            hook,
        )
    }
    pub(crate) fn register_locked(
        &self,
        locks: (
            &CatalogSession<'_>,
            &delete::ActivationGuard,
            &OriginGuard<'_, '_>,
        ),
        workflow_id: &str,
        source: &Path,
        activation: Option<ActivationRecord>,
        active: &impl Fn(&str) -> bool,
        hook: &impl Fn(MutableRegistrationPhase) -> Result<(), MutableError>,
    ) -> Result<MutableRegistration, MutableError> {
        let (session, guard, origin) = locks;
        if !std::ptr::eq(self, session.owner)
            || guard.directory != self.directory
            || !std::ptr::eq(session, origin.session)
            || !std::ptr::eq(guard, origin.activation)
            || origin.origin_id != self.origin(workflow_id)
        {
            return Err(MutableError::Invalid);
        }
        super::validate_workflow_id(workflow_id).map_err(|_| MutableError::Invalid)?;
        let registry = &session.registry;
        let state = &session.state;
        let origin_id = self.origin(workflow_id);
        replacement::ensure_layout(state)?;
        if replacement::exists(registry, workflow_id)? {
            return Err(MutableError::RegistryConflict);
        }
        let id = uuid::Uuid::new_v4().to_string();
        let staging = format!("staging/{id}");
        let input = Root::open(source, true, None)?;
        let mut record = Record {
            operation: "register".into(),
            id,
            workflow_id: workflow_id.into(),
            origin_id: origin_id.clone(),
            digest: String::new(),
            revision: String::new(),
            prior_activation: delete::get(guard, &OriginId(origin_id.clone()))?,
            requested_activation: activation,
            phase: MutableRegistrationPhase::Staging,
            retirement: None,
            history_home: Some(replacement::history_home(self)?),
            history_binding: None,
        };
        persist(state, &record)?;
        hook(record.phase)?;
        if let Err(error) = input.copy_tree("", state, &staging) {
            recover(registry, state, self, guard, &record, &|_| Ok(()))?;
            return Err(error.into());
        }
        hook(MutableRegistrationPhase::StageCopied)?;
        let prepared = validate_stage(
            session,
            state,
            &staging,
            workflow_id,
            active,
            &[],
            |_, _| Ok(()),
        );
        let (digest, revision, ()) = match prepared {
            Ok(v) => v,
            Err(e) => {
                recover(registry, state, self, guard, &record, &|_| Ok(()))?;
                return Err(e);
            }
        };
        record.digest = digest;
        record.revision = revision.clone();
        record.phase = MutableRegistrationPhase::Prepared;
        persist(state, &record)?;
        hook(record.phase)?;
        record.phase = MutableRegistrationPhase::Publishing;
        persist(state, &record)?;
        hook(record.phase)?;
        observe(registry, state, self, guard, &record)?;
        registry.rename_exclusive(&format!(".registry-state/{staging}"), workflow_id)?;
        replacement::sync(registry, state)?;
        hook(MutableRegistrationPhase::Renamed)?;
        record.phase = MutableRegistrationPhase::Published;
        persist(state, &record)?;
        hook(record.phase)?;
        observe(registry, state, self, guard, &record)?;
        delete::set(
            guard,
            OriginId(origin_id.clone()),
            record.requested_activation.clone(),
        )?;
        hook(MutableRegistrationPhase::ActivationApplied)?;
        record.phase = MutableRegistrationPhase::ActivationApplied;
        persist(state, &record)?;
        recover(registry, state, self, guard, &record, hook)?;
        Ok(MutableRegistration {
            workflow_id: WorkflowId::new(workflow_id).map_err(|_| MutableError::Invalid)?,
            origin_id,
            definition_revision: revision,
        })
    }
}

#[cfg(all(test, unix))]
#[path = "registration_tests.rs"]
mod tests;
