//! Durable coordination of replacement publication and source activation.
mod delete_sources;

use super::{
    delete::{self, ActivationGuard},
    history, registration, replacement, retirement,
    store::{CatalogSession, MutableError, hex, lock, verify_catalog_lock},
};
use crate::{
    activation::{ActivationRecord, OriginId},
    catalog::{AdmittedSourceWitness, Catalog, CatalogError, WorkflowQuery},
    coordinator::consolidate::{
        ConsolidationPhase as Phase, ConsolidationRecovery, DeactivateConsolidation,
        DeleteConsolidation, DeleteConsolidationEvent as Event, ReplacementState, RollbackEvidence,
        decide_consolidation_recovery,
    },
    mutable::MutableRegistration,
};
use noko_fsafe::{Identity, OwnerCheck, Root, SyncMode};
use noko_workflow::model::WorkflowId;
use serde::{Deserialize, Serialize};
use std::{collections::BTreeSet, path::Path};

const DIRECTORY: &str = "consolidation";
const RECORD: &str = "pending.json";
const RECORD_LIMIT: u64 = 1024 * 1024;
const SYNC: SyncMode = SyncMode::StandardFsync;

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Source {
    witness: AdmittedSourceWitness,
    prior: Option<ActivationRecord>,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct DirectoryId {
    dev: u64,
    ino: u64,
}

impl From<Identity> for DirectoryId {
    fn from(value: Identity) -> Self {
        Self {
            dev: value.dev,
            ino: value.ino,
        }
    }
}

impl DirectoryId {
    fn matches(&self, value: Identity) -> bool {
        self.dev == value.dev && self.ino == value.ino
    }
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Stage {
    digest: String,
    revision: String,
    identity: DirectoryId,
}

impl Stage {
    fn verify(&self, root: &Root) -> Result<(), MutableError> {
        if !self.identity.matches(root.identity())
            || replacement::transaction_digest(root)? != self.digest
            || hex(&root.read_file("workflow.json", 512 * 1024)?) != self.revision
        {
            return Err(MutableError::RecoveryRequired);
        }
        Ok(())
    }
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    id: String,
    replacement: String,
    origin: OriginId,
    prior: Option<ActivationRecord>,
    requested: Option<ActivationRecord>,
    deactivated: Option<ActivationRecord>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    deletion: Option<delete_sources::Deletion>,
    sources: Vec<Source>,
    // No phase means replacement staging began before Prepared.
    phase: Option<Phase>,
    stage: Option<Stage>,
    retirement: Option<retirement::Proof>,
    registry_identity: DirectoryId,
    state_identity: DirectoryId,
    catalog_identity: DirectoryId,
    activation_identity: DirectoryId,
    history_home: replacement::HistoryHome,
    history_binding: Option<history::HistoryBinding>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Envelope {
    record: Record,
    checksum: String,
}

impl Record {
    fn validate(&self, session: &CatalogSession<'_>) -> Result<(), MutableError> {
        if uuid::Uuid::parse_str(&self.id)
            .ok()
            .map(|id| id.to_string())
            != Some(self.id.clone())
            || super::validate_workflow_id(&self.replacement).is_err()
            || !self.registry_identity.matches(session.registry.identity())
            || !self.state_identity.matches(session.state.identity())
            || !self.catalog_identity.matches(session.catalog_identity)
            || self.origin.0 != session.owner.origin(&self.replacement)
            || self.sources.len() < 2
            || self.deactivated.is_some() == self.deletion.is_some()
            || self.phase.is_some() != self.stage.is_some()
        {
            return Err(MutableError::RecoveryRequired);
        }
        verify_catalog_lock(&session.state, session.catalog_identity)?;
        if let Some(deletion) = &self.deletion {
            deletion.validate(self)?;
        }
        let mut origins = BTreeSet::from([self.origin.0.as_str()]);
        for source in &self.sources {
            let origin = if self.deletion.is_some() {
                source.witness.validate_mutable_origin(session.owner)
            } else {
                source.witness.validate(session.owner)
            }
            .map_err(|_| MutableError::RecoveryRequired)?;
            if origin.0 != source.witness.origin() || !origins.insert(source.witness.origin()) {
                return Err(MutableError::RecoveryRequired);
            }
        }
        replacement::verify_history_home(session.owner, &self.history_home)?;
        if let Some(binding) = &self.history_binding
            && &history::selected_binding(
                &session.owner.history_home,
                &session.owner.directory,
                &session.state,
                &self.replacement,
            )? != binding
        {
            return Err(MutableError::RecoveryRequired);
        }
        Ok(())
    }

    fn check_history_destination(&self, path: &Path) -> Result<(), history::HistoryError> {
        if self.sources.iter().any(|source| {
            let locator = source.witness.locator();
            path.starts_with(locator) || locator.starts_with(path)
        }) {
            return Err(history::HistoryError::Invalid);
        }
        Ok(())
    }

    fn cleanup_proof(&self, identity: Identity) -> retirement::Proof {
        retirement::Proof {
            path: format!("retirement/{}", self.id),
            source: "staging".into(),
            dev: identity.dev,
            ino: identity.ino,
        }
    }

    fn check_staging_capacity(&self) -> Result<(), MutableError> {
        // An interrupted copy may require this proof before its identity is known.
        let mut cleanup = self.clone();
        cleanup.retirement = Some(self.cleanup_proof(Identity {
            dev: u64::MAX,
            ino: u64::MAX,
        }));
        check_record_capacity(&cleanup)
    }

    fn check_prepared_capacity(
        &self,
        stage: &Stage,
        selected: &str,
        source_history: &[String],
    ) -> Result<(), MutableError> {
        let mut projected = self.clone();
        projected.stage = Some(stage.clone());
        projected.phase = Some(Phase::Prepared);
        projected.retirement = Some(self.cleanup_proof(Identity {
            dev: stage.identity.dev,
            ino: stage.identity.ino,
        }));
        check_record_capacity(&projected)?;

        projected.retirement = None;
        projected.phase = Some(Phase::ReplacementPublished);
        check_record_capacity(&projected)?;

        projected.phase = Some(Phase::RetiringSources);
        projected.history_binding = Some(history::HistoryBinding::maximum_size(selected));
        if let Some(deletion) = &mut projected.deletion {
            deletion.selected = Some(source_history.to_vec());
            deletion.histories = delete_sources::project_history_bindings(source_history);
        }
        // Committed differs only in its shorter serialized phase name.
        check_record_capacity(&projected)
    }

    fn check_history_capacity(
        &self,
        selected: &str,
        source_history: &[String],
    ) -> Result<(), history::HistoryError> {
        let mut projected = self.clone();
        projected.history_binding = Some(
            self.history_binding
                .clone()
                .unwrap_or_else(|| history::HistoryBinding::maximum_size(selected)),
        );
        if let Some(deletion) = &mut projected.deletion
            && deletion.histories.is_empty()
        {
            deletion.histories = delete_sources::project_history_bindings(source_history);
        }
        check_record_capacity(&projected).map_err(|_| history::HistoryError::Invalid)
    }

    fn origin_locks(
        &self,
        session: &CatalogSession<'_>,
        create: bool,
    ) -> Result<Vec<noko_flock::LockFile>, MutableError> {
        let paths = self
            .sources
            .iter()
            .map(|source| source.witness.origin())
            .chain([self.origin.0.as_str()])
            .collect::<BTreeSet<_>>()
            .into_iter()
            .map(|origin| format!("locks/{}.lock", hex(origin.as_bytes())))
            .collect::<Vec<_>>();
        if !create {
            for path in &paths {
                session
                    .state
                    .stat_at(path)
                    .map_err(|_| MutableError::RecoveryRequired)?;
            }
        }
        paths
            .iter()
            .map(|path| lock(&session.state, path))
            .collect()
    }

    fn activation_updates(&self, restore: bool) -> Vec<(OriginId, Option<ActivationRecord>)> {
        let replacement = if restore {
            &self.prior
        } else {
            &self.requested
        };
        let mut updates = vec![(self.origin.clone(), replacement.clone())];
        updates.extend(self.sources.iter().map(|source| {
            let value = if restore {
                source.prior.clone()
            } else {
                self.deactivated.clone()
            };
            (OriginId(source.witness.origin().to_owned()), value)
        }));
        if restore {
            // Restore in reverse order to retrace the states admitted during publication.
            updates.reverse();
        }
        updates
    }

    fn verify_activation(&self, guard: &ActivationGuard, live: bool) -> Result<(), MutableError> {
        let may_have_retired =
            matches!(self.phase, Some(Phase::RetiringSources | Phase::Committed));
        let require_retired = live && self.phase == Some(Phase::Committed);
        let check = |origin: &OriginId,
                     prior: &Option<ActivationRecord>,
                     next: &Option<ActivationRecord>| {
            let actual = delete::get(guard, origin)?;
            if (require_retired && &actual != next)
                || (!require_retired && &actual != prior && (!may_have_retired || &actual != next))
            {
                return Err(MutableError::RecoveryRequired);
            }
            Ok(())
        };
        check(&self.origin, &self.prior, &self.requested)?;
        for source in &self.sources {
            check(
                &OriginId(source.witness.origin().to_owned()),
                &source.prior,
                &self.deactivated,
            )?;
        }
        Ok(())
    }
}

fn directory(state: &Root, create: bool) -> Result<Option<Root>, MutableError> {
    if !replacement::exists(state, DIRECTORY)? {
        if !create {
            return Ok(None);
        }
        state.mkdir_at(DIRECTORY, 0o700)?;
        state.sync_dir(SYNC)?;
    }
    let root = state.open_dir(DIRECTORY)?;
    replacement::private_directory(&root)?;
    for name in ["staging", "retirement", "record-staging", "backups"] {
        if !replacement::exists(&root, name)? {
            if !create {
                continue;
            }
            root.mkdir_at(name, 0o700)?;
            root.sync_dir(SYNC)?;
        }
        replacement::private_directory(&root.open_dir(name)?)?;
    }
    Ok(Some(root))
}

fn encode(record: &Record, checksum: &str) -> Result<Vec<u8>, MutableError> {
    #[derive(Serialize)]
    struct RecordRef<'a> {
        record: &'a Record,
        checksum: &'a str,
    }
    let bytes = serde_json::to_vec(&RecordRef { record, checksum })?;
    if bytes.len() as u64 > RECORD_LIMIT {
        return Err(MutableError::Invalid);
    }
    Ok(bytes)
}

fn check_record_capacity(record: &Record) -> Result<(), MutableError> {
    // Lowercase hex checksums always serialize as exactly 64 bytes.
    const CHECKSUM: &str = "0000000000000000000000000000000000000000000000000000000000000000";
    encode(record, CHECKSUM).map(|_| ())
}

fn persist(root: &Root, record: &Record) -> Result<(), MutableError> {
    let bytes = encode(record, &hex(&serde_json::to_vec(record)?))?;
    root.write_atomic("record-staging/pending.json", &bytes, 0o600)?;
    root.rename_at("record-staging/pending.json", RECORD)?;
    root.open_dir("record-staging")?.sync_dir(SYNC)?;
    root.sync_dir(SYNC)?;
    Ok(())
}

fn read(root: &Root) -> Result<Option<Record>, MutableError> {
    for name in root.names_at("")? {
        if !matches!(
            name.as_str(),
            RECORD | "staging" | "retirement" | "record-staging" | "backups"
        ) {
            return Err(MutableError::RecoveryRequired);
        }
    }
    if !replacement::exists(root, RECORD)? {
        for name in ["staging", "retirement", "backups"] {
            if replacement::exists(root, name)? && !root.names_at(name)?.is_empty() {
                return Err(MutableError::RecoveryRequired);
            }
        }
        return Ok(None);
    }
    let bytes = root
        .read_file_checked(
            RECORD,
            RECORD_LIMIT,
            &OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
        )
        .map_err(|_| MutableError::RecoveryRequired)?;
    let envelope: Envelope =
        serde_json::from_slice(&bytes).map_err(|_| MutableError::RecoveryRequired)?;
    if serde_json::to_vec(&envelope)? != bytes
        || envelope.checksum != hex(&serde_json::to_vec(&envelope.record)?)
    {
        return Err(MutableError::RecoveryRequired);
    }
    Ok(Some(envelope.record))
}

fn require_empty_backups(root: &Root) -> Result<(), MutableError> {
    if replacement::exists(root, "backups")? && !root.names_at("backups")?.is_empty() {
        return Err(MutableError::RecoveryRequired);
    }
    Ok(())
}

fn advance(
    root: &Root,
    record: &mut Record,
    phase: Phase,
    hook: &mut impl FnMut(Event) -> Result<(), MutableError>,
) -> Result<(), MutableError> {
    record.phase = Some(phase);
    persist(root, record)?;
    hook(Event::Phase(phase))
}

fn prepare_source_history(
    session: &CatalogSession<'_>,
    root: &Root,
    record: &mut Record,
) -> Result<Vec<String>, MutableError> {
    let Some(deletion) = record.deletion.as_ref() else {
        return Ok(Vec::new());
    };
    if !deletion.histories.is_empty() {
        return Ok(Vec::new());
    }
    delete_sources::observe(session, root, record, true)?;
    let selected = match &deletion.selected {
        Some(selected) if !selected.is_empty() => return Ok(selected.clone()),
        Some(_) => delete_sources::check_live_history(session, record)?,
        None => delete_sources::recover_predecessor_history(session, record)?,
    };
    let replacement_location = history::recheck_stage_destination(
        &session.owner.history_home,
        &session.owner.directory,
        &session.state,
        &record.replacement,
        &session.registry.open_dir(&record.replacement)?,
        |destination| record.check_history_destination(destination),
    )?;
    record
        .deletion
        .as_mut()
        .ok_or(MutableError::RecoveryRequired)?
        .selected = Some(selected.clone());
    record.check_history_capacity(&replacement_location, &selected)?;
    persist(root, record)?;
    Ok(selected)
}

fn require_delete_survivors(
    session: &CatalogSession<'_>,
    guard: &ActivationGuard,
    record: &Record,
    staged: Option<&Root>,
) -> Result<(), MutableError> {
    let retiring: Vec<_> = record
        .sources
        .iter()
        .filter_map(|source| source.witness.mutable_id())
        .collect();
    let active = |id: &str| {
        matches!(
            delete::get(guard, &OriginId(session.owner.origin(id))),
            Ok(None)
        )
    };
    registration::validate_current_survivors(
        session,
        &record.replacement,
        staged,
        &active,
        &retiring,
    )
    .map_err(|_| MutableError::RecoveryRequired)
}

fn finish(
    session: &CatalogSession<'_>,
    root: &Root,
    guard: &ActivationGuard,
    record: &mut Record,
    mut hook: impl FnMut(Event) -> Result<(), MutableError>,
) -> Result<(), MutableError> {
    record.validate(session)?;
    let stage = format!("staging/{}", record.id);
    let live = replacement::exists(&session.registry, &record.replacement)?;
    let staged = replacement::exists(&root.open_dir("staging")?, &record.id)?;
    if root.names_at("staging")?.iter().any(|id| id != &record.id)
        || (live && (staged || record.stage.is_none() || record.retirement.is_some()))
        || (staged && record.phase.is_some_and(|phase| phase != Phase::Prepared))
    {
        return Err(MutableError::RecoveryRequired);
    }
    if record.deletion.is_none() || record.phase.is_none_or(|phase| phase == Phase::Prepared) {
        retirement::preflight_namespace(root, &[(&record.id, record.retirement.as_ref())])?;
    }
    retirement::observe(
        root,
        &record.id,
        "staging",
        record.retirement.as_ref(),
        !live,
    )?;
    if staged && let Some(expected) = &record.stage {
        expected.verify(&root.open_dir(&stage)?)?;
    }
    let replacement = if live {
        let expected = record
            .stage
            .as_ref()
            .ok_or(MutableError::RecoveryRequired)?;
        expected.verify(&session.registry.open_dir(&record.replacement)?)?;
        ReplacementState::DigestMatches
    } else {
        ReplacementState::Missing
    };
    if record.deletion.is_some() {
        if !live && record.phase.is_none_or(|phase| phase == Phase::Prepared) {
            require_empty_backups(root)?;
            for source in &record.sources {
                source
                    .witness
                    .validate(session.owner)
                    .map_err(|_| MutableError::RecoveryRequired)?;
            }
        } else {
            delete_sources::observe(session, root, record, live)?;
        }
    } else {
        require_empty_backups(root)?;
    }
    record.verify_activation(guard, live)?;
    let decision = decide_consolidation_recovery(
        record.phase.unwrap_or(Phase::Prepared),
        replacement,
        RollbackEvidence::Verified,
    );
    let updates = match decision {
        ConsolidationRecovery::FinishRetiringSources if record.phase != Some(Phase::Committed) => {
            record.activation_updates(false)
        }
        ConsolidationRecovery::RollBack => record.activation_updates(true),
        _ => Vec::new(),
    };
    if !updates.is_empty() {
        delete::validate_activation_updates(guard, &updates)
            .map_err(|_| MutableError::RecoveryRequired)?;
    }
    // Persist both a witnessed publication and a witnessed absence before acting on it.
    session.registry.sync_dir(SYNC)?;
    root.open_dir("staging")?.sync_dir(SYNC)?;
    match decision {
        ConsolidationRecovery::FinishRetiringSources => {
            if record.phase == Some(Phase::Prepared) {
                advance(root, record, Phase::ReplacementPublished, &mut hook)?;
            }
            if record.phase == Some(Phase::ReplacementPublished) {
                if let Some(deletion) = &mut record.deletion
                    && deletion.selected.is_none()
                {
                    // A predecessor at this phase has not started history capture.
                    deletion.selected = Some(Vec::new());
                }
                advance(root, record, Phase::RetiringSources, &mut hook)?;
            }
            if record.phase == Some(Phase::RetiringSources) {
                if record.deletion.is_some() {
                    require_delete_survivors(session, guard, record, None)?;
                }
                let source_history = prepare_source_history(session, root, record)?;
                history::capture_checked(
                    (&session.owner.history_home, session.owner.clock.as_ref()),
                    (&session.owner.directory, &session.registry, &session.state),
                    &record.replacement,
                    &record.id,
                    (false, None),
                    |destination, selected| {
                        record.check_history_destination(destination)?;
                        record.check_history_capacity(selected, &source_history)
                    },
                )?;
                record.history_binding = Some(history::selected_binding(
                    &session.owner.history_home,
                    &session.owner.directory,
                    &session.state,
                    &record.replacement,
                )?);
                if !source_history.is_empty() {
                    let histories =
                        delete_sources::capture_histories(session, record, &source_history)?;
                    record
                        .deletion
                        .as_mut()
                        .ok_or(MutableError::RecoveryRequired)?
                        .histories = histories;
                }
                record.validate(session)?;
                record
                    .stage
                    .as_ref()
                    .ok_or(MutableError::RecoveryRequired)?
                    .verify(&session.registry.open_dir(&record.replacement)?)?;
                persist(root, record)?;
                if record.deletion.is_some() {
                    delete_sources::retire(session, root, record, &mut hook)?;
                }
                for (origin, value) in updates {
                    delete::set(guard, origin, value)?;
                }
                advance(root, record, Phase::Committed, &mut hook)?;
            }
            if record.deletion.is_some() {
                require_delete_survivors(session, guard, record, None)?;
                history::verify_after_snapshot(
                    (
                        &session.owner.history_home,
                        &session.owner.directory,
                        &session.registry,
                        &session.state,
                    ),
                    &record.replacement,
                    &record.id,
                    record
                        .history_binding
                        .as_ref()
                        .ok_or(MutableError::RecoveryRequired)?,
                )
                .map_err(|_| MutableError::RecoveryRequired)?;
                delete_sources::cleanup(session, root, record, &mut hook)?;
            }
        }
        ConsolidationRecovery::RollBack => {
            if record.deletion.is_some() {
                delete_sources::restore(session, root, record, &mut hook)?;
            }
            for (origin, value) in updates {
                delete::set(guard, origin, value)?;
            }
        }
        ConsolidationRecovery::DiscardPrepared => {
            if record.retirement.is_none()
                && let Some(proof) = retirement::proof(root, &record.id, "staging")?
            {
                record.retirement = Some(proof);
                persist(root, record)?;
            }
            if let Some(proof) = &record.retirement {
                retirement::remove(root, &record.id, "staging", proof, || Ok(()))?;
            }
        }
        ConsolidationRecovery::FailClosed => return Err(MutableError::RecoveryRequired),
    }
    root.unlink_at(RECORD)?;
    root.sync_dir(SYNC)?;
    Ok(())
}

pub(super) fn has_pending(state: &Root) -> Result<bool, MutableError> {
    let Some(root) = directory(state, false)? else {
        return Ok(false);
    };
    replacement::exists(&root, RECORD)
}

pub(super) fn recover_pending(session: &CatalogSession<'_>) -> Result<(), MutableError> {
    let Some(root) = directory(&session.state, false)? else {
        return Ok(());
    };
    let Some(mut record) = read(&root)? else {
        return Ok(());
    };
    if !session.state.names_at("transactions")?.is_empty() {
        return Err(MutableError::RecoveryRequired);
    }
    retirement::preflight_namespace(&session.state, &[])?;
    record.validate(session)?;
    let home = session
        .owner
        .directory
        .parent()
        .ok_or(MutableError::RecoveryRequired)?;
    let activation = Root::open(home, true, None)?.open_dir("workflow-state")?;
    if !record.activation_identity.matches(activation.identity())
        || activation.stat_at("activation.lock").is_err()
    {
        return Err(MutableError::RecoveryRequired);
    }
    let guard = delete::activation(session.owner, false)?;
    let _locks = record.origin_locks(session, false)?;
    finish(session, &root, &guard, &mut record, |_| Ok(()))
}

pub(crate) fn deactivate(
    catalog: &Catalog,
    request: DeactivateConsolidation<'_>,
    mut hook: impl FnMut(Phase) -> Result<(), MutableError>,
) -> Result<MutableRegistration, CatalogError> {
    run(
        catalog,
        Request {
            sources: request.sources,
            replacement_id: request.replacement_id,
            replacement: request.replacement,
            replacement_activation: request.replacement_activation,
            source_deactivation: Some(request.source_deactivation),
        },
        |event| match event {
            Event::Phase(phase) => hook(phase),
            _ => Ok(()),
        },
    )
}

pub(crate) fn delete_sources(
    catalog: &Catalog,
    request: DeleteConsolidation<'_>,
    hook: impl FnMut(Event) -> Result<(), MutableError>,
) -> Result<MutableRegistration, CatalogError> {
    run(
        catalog,
        Request {
            sources: request.sources,
            replacement_id: request.replacement_id,
            replacement: request.replacement,
            replacement_activation: request.replacement_activation,
            source_deactivation: None,
        },
        hook,
    )
}

struct Request<'a> {
    sources: &'a [WorkflowQuery],
    replacement_id: &'a str,
    replacement: &'a Path,
    replacement_activation: Option<ActivationRecord>,
    source_deactivation: Option<ActivationRecord>,
}

fn run(
    catalog: &Catalog,
    request: Request<'_>,
    mut hook: impl FnMut(Event) -> Result<(), MutableError>,
) -> Result<MutableRegistration, CatalogError> {
    if request.sources.len() < 2 {
        return Err(MutableError::Invalid.into());
    }
    let workflow_id = WorkflowId::new(request.replacement_id).map_err(|_| MutableError::Invalid)?;
    super::validate_workflow_id(request.replacement_id).map_err(|_| MutableError::Invalid)?;
    let session = catalog.optional_session()?.ok_or(MutableError::Invalid)?;
    let guard = session.activation_guard()?;
    if catalog.list_locked(Some(&session))?.iter().any(|entry| {
        entry.workflow_id == request.replacement_id
            || entry.candidate.workflow_name == request.replacement_id
    }) || replacement::exists(&session.registry, request.replacement_id)?
    {
        return Err(CatalogError::DuplicateWorkflow);
    }
    let input = Root::open(request.replacement, true, None).map_err(MutableError::from)?;
    let origin = OriginId(session.owner.origin(request.replacement_id));
    let deleting = request.source_deactivation.is_none();
    let mut sources = Vec::with_capacity(request.sources.len());
    for query in request.sources {
        let witness = catalog.admit_consolidation_source_locked(Some(&session), query)?;
        if deleting && witness.mutable_id().is_none() {
            return Err(CatalogError::InvalidSource);
        }
        let prior = delete::get(&guard, &OriginId(witness.origin().to_owned()))?;
        sources.push(Source { witness, prior });
    }
    let mut record = Record {
        id: uuid::Uuid::new_v4().to_string(),
        replacement: request.replacement_id.into(),
        prior: delete::get(&guard, &origin)?,
        origin,
        requested: request.replacement_activation,
        deactivated: request.source_deactivation,
        deletion: deleting.then(delete_sources::Deletion::fresh),
        sources,
        phase: None,
        stage: None,
        retirement: None,
        registry_identity: session.registry.identity().into(),
        state_identity: session.state.identity().into(),
        catalog_identity: session.catalog_identity.into(),
        activation_identity: guard.state_identity.into(),
        history_home: replacement::history_home(session.owner)?,
        history_binding: None,
    };
    record.validate(&session)?;
    record.check_staging_capacity()?;
    delete::validate_activation_updates(&guard, &record.activation_updates(false))?;
    let _locks = record.origin_locks(&session, true)?;
    replacement::ensure_layout(&session.state)?;
    let root = directory(&session.state, true)?.ok_or(MutableError::Invalid)?;
    // Replay requires the same lock names. Make those names durable before the journal.
    let home = session
        .owner
        .directory
        .parent()
        .ok_or(MutableError::Invalid)?;
    let activation = Root::open(home, true, None)?.open_dir("workflow-state")?;
    if activation.identity() != guard.state_identity {
        return Err(MutableError::RecoveryRequired.into());
    }
    activation.sync_dir(SYNC)?;
    session.state.open_dir("locks")?.sync_dir(SYNC)?;
    session.state.sync_dir(SYNC)?;
    session.registry.sync_dir(SYNC)?;
    verify_catalog_lock(&session.state, session.catalog_identity)?;
    persist(&root, &record)?;
    let staging = format!("staging/{}", record.id);
    let prepare = || -> Result<Stage, MutableError> {
        input.copy_tree("", &root, &staging)?;
        let active = |workflow_id: &str| {
            let origin = OriginId(session.owner.origin(workflow_id));
            !record
                .sources
                .iter()
                .any(|source| source.witness.origin() == origin.0)
                && matches!(delete::get(&guard, &origin), Ok(None))
        };
        let (digest, revision, (selected, source_history)) = registration::validate_stage(
            &session,
            &root,
            &staging,
            request.replacement_id,
            &active,
            &if deleting {
                record
                    .sources
                    .iter()
                    .filter_map(|source| source.witness.mutable_id())
                    .collect::<Vec<_>>()
            } else {
                Vec::new()
            },
            |registry_context, candidate| {
                let selected = history::validate_stage_location(
                    &session.owner.history_home,
                    &session.owner.directory,
                    &session.state,
                    request.replacement_id,
                    candidate,
                    deleting,
                    |destination| record.check_history_destination(destination),
                )?;
                let source_history = if deleting {
                    delete_sources::preflight_history(&session, registry_context, &record)?
                } else {
                    Vec::new()
                };
                Ok((selected, source_history))
            },
        )?;
        let stage = Stage {
            digest,
            revision,
            identity: root.open_dir(&staging)?.identity().into(),
        };
        record.check_prepared_capacity(&stage, &selected, &source_history)?;
        Ok(stage)
    };
    let stage = match prepare() {
        Ok(value) => value,
        Err(error) => {
            finish(&session, &root, &guard, &mut record, |_| Ok(()))?;
            return Err(error.into());
        }
    };
    let revision = stage.revision.clone();
    record.stage = Some(stage);
    advance(&root, &mut record, Phase::Prepared, &mut hook)?;
    record.validate(&session)?;
    record.verify_activation(&guard, false)?;
    let staged = root.open_dir(&staging).map_err(MutableError::from)?;
    let check_publication = || -> Result<(), MutableError> {
        let stage = record
            .stage
            .as_ref()
            .ok_or(MutableError::RecoveryRequired)?;
        stage.verify(&staged)?;
        let selected = history::recheck_stage_destination(
            &session.owner.history_home,
            &session.owner.directory,
            &session.state,
            request.replacement_id,
            &staged,
            |destination| record.check_history_destination(destination),
        )?;
        let source_history = if deleting {
            require_delete_survivors(&session, &guard, &record, Some(&staged))?;
            stage.verify(&staged)?;
            delete_sources::check_live_history(&session, &record)?
        } else {
            Vec::new()
        };
        record.check_prepared_capacity(stage, &selected, &source_history)
    };
    if let Err(error) = check_publication() {
        finish(&session, &root, &guard, &mut record, |_| Ok(()))?;
        return Err(error.into());
    }
    session
        .registry
        .rename_exclusive(
            &format!(".registry-state/{DIRECTORY}/{staging}"),
            request.replacement_id,
        )
        .map_err(MutableError::from)?;
    finish(&session, &root, &guard, &mut record, &mut hook)?;
    Ok(MutableRegistration {
        workflow_id,
        origin_id: record.origin.0,
        definition_revision: revision,
    })
}
