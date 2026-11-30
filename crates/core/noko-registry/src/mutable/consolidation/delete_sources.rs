//! Authenticated source moves and restartable backup cleanup for Delete consolidation.
#[cfg(all(test, unix))]
mod sync_tests;

use super::{
    CatalogSession, DIRECTORY, MutableError, Phase, Record, SYNC, Source, history, persist,
    replacement, retirement,
};
use crate::coordinator::consolidate::DeleteConsolidationEvent as Event;
use noko_fsafe::Root;
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Deletion {
    pub(super) histories: Vec<history::HistoryBinding>,
    // Absent means a predecessor may already have captured history.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) selected: Option<Vec<String>>,
    cleanup_started: bool,
    rolling_back: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Location {
    Live,
    Backup,
    Retired,
    Removed,
}

impl Deletion {
    pub(super) fn fresh() -> Self {
        Self {
            selected: Some(Vec::new()),
            ..Self::default()
        }
    }

    pub(super) fn validate(&self, record: &Record) -> Result<(), MutableError> {
        let retiring = record.phase == Some(Phase::RetiringSources);
        let committed = record.phase == Some(Phase::Committed);
        if (self.cleanup_started && !committed)
            || (self.rolling_back
                && !retiring
                && !committed
                && record.phase != Some(Phase::ReplacementPublished))
            || (!self.histories.is_empty()
                && ((!retiring && !committed) || self.histories.len() != record.sources.len()))
            || (committed && self.histories.is_empty())
            || (!self.histories.is_empty() && record.history_binding.is_none())
            || self.selected.as_ref().is_some_and(|selected| {
                if selected.is_empty() {
                    !self.histories.is_empty()
                } else {
                    (!retiring && !committed) || selected.len() != record.sources.len()
                }
            })
        {
            return Err(MutableError::RecoveryRequired);
        }
        Ok(())
    }

    pub(super) fn require_history_bindings(
        &self,
        session: &CatalogSession<'_>,
        record: &Record,
    ) -> Result<(), MutableError> {
        for (source, binding) in record.sources.iter().zip(&self.histories) {
            let workflow = workflow_id(source)?;
            history::verify_before_delete(
                &session.owner.history_home,
                &session.owner.directory,
                &session.state,
                workflow,
                source.witness.locator(),
                &record.id,
                binding,
            )
            .map_err(|_| MutableError::RecoveryRequired)?;
        }
        Ok(())
    }
}

fn workflow_id(source: &Source) -> Result<&str, MutableError> {
    source
        .witness
        .mutable_id()
        .ok_or(MutableError::RecoveryRequired)
}

fn proof(source: &Source) -> retirement::Proof {
    let identity = source.witness.identity();
    retirement::Proof {
        path: format!("retirement/{}", source.witness.origin()),
        source: "backups".into(),
        dev: identity.dev,
        ino: identity.ino,
    }
}

fn directory(root: &Root, name: &str) -> Result<Root, MutableError> {
    let directory = root.open_dir(name)?;
    replacement::private_directory(&directory)?;
    Ok(directory)
}

fn locate(
    session: &CatalogSession<'_>,
    root: &Root,
    deletion: &Deletion,
    sources: &[Source],
    replacement_live: bool,
    committed: bool,
) -> Result<Vec<Location>, MutableError> {
    if replacement_live && deletion.rolling_back {
        return Err(MutableError::RecoveryRequired);
    }
    let backups = directory(root, "backups")?;
    let retired = directory(root, "retirement")?;
    let names: BTreeSet<_> = sources
        .iter()
        .map(|source| source.witness.origin())
        .collect();
    if backups
        .names_at("")?
        .iter()
        .any(|name| !names.contains(name.as_str()))
        || retired
            .names_at("")?
            .iter()
            .any(|name| !deletion.cleanup_started || !names.contains(name.as_str()))
    {
        return Err(MutableError::RecoveryRequired);
    }
    let mut locations = Vec::with_capacity(sources.len());
    for source in sources {
        let name = workflow_id(source)?;
        let key = source.witness.origin();
        let live = replacement::exists(&session.registry, name)?;
        let backup = replacement::exists(&backups, key)?;
        let retirement = replacement::exists(&retired, key)?;
        let (location, exact_at) = match (live, backup, retirement) {
            (true, false, false) if !committed || (!replacement_live && deletion.rolling_back) => {
                (Location::Live, Some((&session.registry, name)))
            }
            (false, true, false) if !deletion.histories.is_empty() => {
                (Location::Backup, Some((&backups, key)))
            }
            (false, false, true) if deletion.cleanup_started => {
                retirement::observe(root, key, "backups", Some(&proof(source)), true)?;
                let exact_at = (!replacement_live).then_some((&retired, key));
                (Location::Retired, exact_at)
            }
            (false, false, false) if deletion.cleanup_started && replacement_live => {
                (Location::Removed, None)
            }
            _ => return Err(MutableError::RecoveryRequired),
        };
        if let Some((parent, leaf)) = exact_at {
            source
                .witness
                .validate_relocated(parent, leaf)
                .map_err(|_| MutableError::RecoveryRequired)?;
        }
        locations.push(location);
    }
    Ok(locations)
}

fn verify_replacement(
    session: &CatalogSession<'_>,
    record: &Record,
    expected_live: bool,
) -> Result<(), MutableError> {
    if replacement::exists(&session.registry, &record.replacement)? != expected_live {
        return Err(MutableError::RecoveryRequired);
    }
    if expected_live {
        record
            .stage
            .as_ref()
            .ok_or(MutableError::RecoveryRequired)?
            .verify(&session.registry.open_dir(&record.replacement)?)?;
    }
    Ok(())
}

fn observe_locations(
    session: &CatalogSession<'_>,
    root: &Root,
    record: &Record,
    replacement_live: bool,
) -> Result<Vec<Location>, MutableError> {
    let deletion = record
        .deletion
        .as_ref()
        .ok_or(MutableError::RecoveryRequired)?;
    verify_replacement(session, record, replacement_live)?;
    locate(
        session,
        root,
        deletion,
        &record.sources,
        replacement_live,
        record.phase == Some(Phase::Committed),
    )
}

pub(super) fn observe(
    session: &CatalogSession<'_>,
    root: &Root,
    record: &Record,
    replacement_live: bool,
) -> Result<(), MutableError> {
    record
        .deletion
        .as_ref()
        .ok_or(MutableError::RecoveryRequired)?
        .require_history_bindings(session, record)?;
    observe_locations(session, root, record, replacement_live).map(|_| ())
}

fn check_history_destination(
    record: &Record,
    session: &CatalogSession<'_>,
    destination: &std::path::Path,
) -> Result<(), history::HistoryError> {
    record.check_history_destination(destination)?;
    if destination.starts_with(session.registry.stable_path()?.join(&record.replacement)) {
        return Err(history::HistoryError::Invalid);
    }
    Ok(())
}

pub(super) fn project_history_bindings(selected: &[String]) -> Vec<history::HistoryBinding> {
    selected
        .iter()
        .map(|relative| {
            // Between retries, earlier captures can create the standard default.
            let largest_default = if relative == ".noko/workflow-history" {
                ".riela/workflow-history"
            } else {
                relative
            };
            history::HistoryBinding::maximum_size(largest_default)
        })
        .collect()
}

pub(super) fn preflight_history(
    session: &CatalogSession<'_>,
    registry_context: &Root,
    record: &Record,
) -> Result<Vec<String>, MutableError> {
    record
        .sources
        .iter()
        .map(|source| {
            let name = workflow_id(source)?;
            Ok(history::validate_stage_location(
                &session.owner.history_home,
                &session.owner.directory,
                &session.state,
                name,
                &registry_context.open_dir(name)?,
                true,
                |destination| check_history_destination(record, session, destination),
            )?)
        })
        .collect()
}

pub(super) fn recover_predecessor_history(
    session: &CatalogSession<'_>,
    record: &Record,
) -> Result<Vec<String>, MutableError> {
    let fixed = |workflow: &str| -> Result<_, MutableError> {
        Ok((
            workflow.to_owned(),
            history::fixed_stage_location(
                &session.owner.history_home,
                &session.owner.directory,
                &session.state,
                workflow,
                &session.registry.open_dir(workflow)?,
            )?,
        ))
    };
    let mut destinations = record
        .sources
        .iter()
        .map(|source| fixed(workflow_id(source)?))
        .collect::<Result<Vec<_>, _>>()?;
    if destinations.iter().any(|(_, relative)| relative.is_none()) {
        destinations.push(fixed(&record.replacement)?);
        if !history::predecessor_default_is_proven(&session.owner.history_home, &destinations)? {
            return Err(MutableError::RecoveryRequired);
        }
    }
    check_live_history(session, record)
}

pub(super) fn check_live_history(
    session: &CatalogSession<'_>,
    record: &Record,
) -> Result<Vec<String>, MutableError> {
    record
        .sources
        .iter()
        .map(|source| {
            let name = workflow_id(source)?;
            Ok(history::recheck_stage_destination(
                &session.owner.history_home,
                &session.owner.directory,
                &session.state,
                name,
                &session.registry.open_dir(name)?,
                |destination| check_history_destination(record, session, destination),
            )?)
        })
        .collect()
}

pub(super) fn capture_histories(
    session: &CatalogSession<'_>,
    record: &Record,
    selected: &[String],
) -> Result<Vec<history::HistoryBinding>, MutableError> {
    record
        .sources
        .iter()
        .zip(selected)
        .map(|(source, expected)| {
            let name = workflow_id(source)?;
            history::capture_checked(
                (&session.owner.history_home, session.owner.clock.as_ref()),
                (&session.owner.directory, &session.registry, &session.state),
                name,
                &record.id,
                (true, Some(expected)),
                |destination, actual| {
                    check_history_destination(record, session, destination)?;
                    if actual != expected {
                        return Err(history::HistoryError::Invalid);
                    }
                    Ok(())
                },
            )?;
            Ok(history::selected_binding(
                &session.owner.history_home,
                &session.owner.directory,
                &session.state,
                name,
            )?)
        })
        .collect()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ObservedParent {
    MovedRegistry,
    MovedBackups,
    RemovedBackups,
    RemovedRetirement,
}

fn sync_observed_parent(root: &Root, _parent: ObservedParent) -> Result<(), MutableError> {
    #[cfg(all(test, unix))]
    sync_tests::before_sync(_parent)?;
    root.sync_dir(SYNC)?;
    #[cfg(all(test, unix))]
    sync_tests::after_sync(_parent);
    Ok(())
}

pub(super) fn retire(
    session: &CatalogSession<'_>,
    root: &Root,
    record: &Record,
    hook: &mut impl FnMut(Event) -> Result<(), MutableError>,
) -> Result<(), MutableError> {
    observe(session, root, record, true)?;
    let backups = directory(root, "backups")?;
    let locations = observe_locations(session, root, record, true)?;
    for (source, location) in record.sources.iter().zip(locations) {
        if location != Location::Live {
            sync_observed_parent(&session.registry, ObservedParent::MovedRegistry)?;
            sync_observed_parent(&backups, ObservedParent::MovedBackups)?;
            continue;
        }
        verify_replacement(session, record, true)?;
        let name = workflow_id(source)?;
        source
            .witness
            .validate_relocated(&session.registry, name)
            .map_err(|_| MutableError::RecoveryRequired)?;
        let key = source.witness.origin();
        session
            .registry
            .rename_exclusive(name, &format!(".registry-state/{DIRECTORY}/backups/{key}"))?;
        session.registry.sync_dir(SYNC)?;
        backups.sync_dir(SYNC)?;
        hook(Event::SourceBackedUp(name.into()))?;
    }
    observe(session, root, record, true)
}

pub(super) fn restore(
    session: &CatalogSession<'_>,
    root: &Root,
    record: &mut Record,
    hook: &mut impl FnMut(Event) -> Result<(), MutableError>,
) -> Result<(), MutableError> {
    let backups = directory(root, "backups")?;
    let retired = directory(root, "retirement")?;
    // Make the observed absence durable before declaring or continuing rollback.
    session.registry.sync_dir(SYNC)?;
    backups.sync_dir(SYNC)?;
    retired.sync_dir(SYNC)?;
    let deletion = record
        .deletion
        .as_mut()
        .ok_or(MutableError::RecoveryRequired)?;
    if !deletion.rolling_back {
        deletion.rolling_back = true;
        persist(root, record)?;
    }
    let locations = observe_locations(session, root, record, false)?;
    for (source, location) in record.sources.iter().zip(locations).rev() {
        let (from, parent) = match location {
            Location::Backup => ("backups", &backups),
            Location::Retired => ("retirement", &retired),
            Location::Live => continue,
            Location::Removed => return Err(MutableError::RecoveryRequired),
        };
        let name = workflow_id(source)?;
        let key = source.witness.origin();
        session
            .registry
            .rename_exclusive(&format!(".registry-state/{DIRECTORY}/{from}/{key}"), name)?;
        session.registry.sync_dir(SYNC)?;
        parent.sync_dir(SYNC)?;
        hook(Event::SourceRestored(name.into()))?;
    }
    observe(session, root, record, false)
}

pub(super) fn cleanup(
    session: &CatalogSession<'_>,
    root: &Root,
    record: &mut Record,
    hook: &mut impl FnMut(Event) -> Result<(), MutableError>,
) -> Result<(), MutableError> {
    observe(session, root, record, true)?;
    let deletion = record
        .deletion
        .as_mut()
        .ok_or(MutableError::RecoveryRequired)?;
    if !deletion.cleanup_started {
        deletion.cleanup_started = true;
        persist(root, record)?;
        hook(Event::BackupCleanupPrepared)?;
    }
    let locations = observe_locations(session, root, record, true)?;
    let backups = directory(root, "backups")?;
    let retired = directory(root, "retirement")?;
    for (source, location) in record.sources.iter().zip(locations) {
        if location == Location::Removed {
            sync_observed_parent(&backups, ObservedParent::RemovedBackups)?;
            sync_observed_parent(&retired, ObservedParent::RemovedRetirement)?;
            continue;
        }
        verify_replacement(session, record, true)?;
        let workflow = workflow_id(source)?;
        let key = source.witness.origin();
        if location == Location::Backup {
            source
                .witness
                .validate_relocated(&backups, key)
                .map_err(|_| MutableError::RecoveryRequired)?;
        }
        retirement::remove(root, key, "backups", &proof(source), || {
            hook(Event::BackupRetired(workflow.into()))?;
            verify_replacement(session, record, true)
        })?;
    }
    observe(session, root, record, true)
}
