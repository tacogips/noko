//! SQLite-free compare-and-write contract for definition lifecycle operations.
use super::{DefinitionService, DefinitionSnapshot, DefinitionStore, EditError};
use crate::definition::{
    Document,
    drift::{AUTO_SYNC_ACTOR, Drift, SourceProblem, classify_drift},
};
use serde_json::Value;
use std::collections::BTreeSet;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SourceBaseline {
    pub version_id: String,
    pub digest: String,
}

/// A single transactional view of the head, import baseline, history and pins.
#[derive(Debug, Clone, PartialEq)]
pub struct DefinitionState {
    pub snapshot: DefinitionSnapshot,
    pub last_source: Option<SourceBaseline>,
    pub pinned_versions: BTreeSet<String>,
    /// Incremented by the adapter on every change, including pin and history updates.
    pub generation: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VersionGuard {
    pub version_id: String,
    pub generation: u64,
}

impl DefinitionState {
    fn guard(&self) -> VersionGuard {
        VersionGuard {
            version_id: self.snapshot.current.id.clone(),
            generation: self.generation,
        }
    }

    pub(super) fn document(&self, target: Option<&str>) -> Result<Document, EditError> {
        let revision = match target {
            Some(id) if self.snapshot.current.id != id => self
                .snapshot
                .history
                .iter()
                .find(|revision| revision.id == id)
                .ok_or(EditError::NotFound)?,
            _ => &self.snapshot.current,
        };
        let document: Document =
            serde_json::from_value(revision.document.clone()).map_err(|_| EditError::Store)?;
        document.validate().map_err(|_| EditError::Store)?;
        Ok(document)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SourceOperation {
    Seed,
    Import,
    ForceUpdate,
    AutoSync,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Audit {
    pub actor: String,
    pub reason: String,
}

/// One mutation to commit as a unit together with the audit and new generation.
#[derive(Debug, Clone, PartialEq)]
pub enum Change {
    /// Append a source version and move both current and last-source pointers to it.
    FromSource {
        document: Value,
        digest: String,
        operation: SourceOperation,
    },
    /// Remove only the supplied unprotected versions and preserve history ordering.
    RemoveVersions(BTreeSet<String>),
}

#[derive(Debug, Clone, PartialEq)]
pub struct ConditionalLifecycle {
    /// None requires that no head exists. Some checks both version and generation.
    pub expected: Option<VersionGuard>,
    pub change: Change,
    pub audit: Audit,
}

/// The implementation owns its transaction and durable storage. Each successful
/// apply updates all affected state, pins, cursor and audit within one transaction.
/// The inherited compare_and_write must also increment this generation while
/// keeping the last-source baseline. Never acknowledge success or mutate state
/// on a failed comparison.
pub trait DefinitionLifecycleStore: DefinitionStore {
    fn load_state(&self) -> Result<Option<DefinitionState>, EditError>;
    fn apply(&self, mutation: ConditionalLifecycle) -> Result<DefinitionState, EditError>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImportMode<'a> {
    Check,
    Force {
        expected_version_id: &'a str,
        reason: &'a str,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImportOutcome {
    Seeded,
    Unchanged,
    Differs,
    ForceUpdated,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ImportResult {
    pub outcome: ImportOutcome,
    pub state: DefinitionState,
    pub diff: Vec<DiffEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DriftReport {
    pub outcome: Drift,
    pub source_digest: Option<String>,
    pub current_digest: String,
    pub baseline_digest: Option<String>,
    pub current_version_id: String,
    pub baseline_version_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SourceSyncResult {
    pub report: DriftReport,
    pub state: DefinitionState,
    pub synced: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct RetentionOutcome {
    pub state: DefinitionState,
    pub removed: BTreeSet<String>,
    pub dry_run: bool,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum DiffTarget<'a> {
    Current,
    Version(&'a str),
    Source(&'a Document),
}

#[derive(Debug, Clone, PartialEq)]
pub struct DiffEntry {
    pub path: String,
    pub before: Option<Value>,
    pub after: Option<Value>,
}

fn require_audit(actor: &str, reason: &str) -> Result<Audit, EditError> {
    if actor.trim().is_empty() || reason.trim().is_empty() {
        return Err(EditError::InvalidInput);
    }
    Ok(Audit {
        actor: actor.to_owned(),
        reason: reason.to_owned(),
    })
}

fn digest(document: &Document) -> Result<String, EditError> {
    document.digest().map_err(|_| EditError::InvalidInput)
}

fn from_source(
    expected: Option<VersionGuard>,
    document: &Document,
    digest: String,
    operation: SourceOperation,
    audit: Audit,
) -> Result<ConditionalLifecycle, EditError> {
    Ok(ConditionalLifecycle {
        expected,
        change: Change::FromSource {
            document: serde_json::to_value(document).map_err(|_| EditError::InvalidInput)?,
            digest,
            operation,
        },
        audit,
    })
}

fn require_same_workflow(current: &Document, incoming: &Document) -> Result<(), EditError> {
    if current.runtime.workflow.id != incoming.runtime.workflow.id {
        return Err(EditError::InvalidInput);
    }
    Ok(())
}

fn report(
    state: &DefinitionState,
    current: &Document,
    source: Result<&Document, SourceProblem>,
) -> Result<DriftReport, EditError> {
    let current_digest = digest(current)?;
    let file_digest = source.and_then(|document| {
        require_same_workflow(current, document)
            .and_then(|()| digest(document))
            .map_err(|_| SourceProblem::Invalid)
    });
    let baseline = state.last_source.as_ref();
    let outcome = classify_drift(
        file_digest.as_deref().map_err(|problem| *problem),
        &current_digest,
        baseline.map(|base| base.digest.as_str()),
        baseline.is_some_and(|base| base.version_id == state.snapshot.current.id),
    );
    Ok(DriftReport {
        outcome,
        source_digest: file_digest.ok(),
        current_digest,
        baseline_digest: baseline.map(|base| base.digest.clone()),
        current_version_id: state.snapshot.current.id.clone(),
        baseline_version_id: baseline.map(|base| base.version_id.clone()),
    })
}

fn structural_diff(before: &Document, after: &Document) -> Result<Vec<DiffEntry>, EditError> {
    fn segment(path: &str, key: &str) -> String {
        format!("{path}/{}", key.replace('~', "~0").replace('/', "~1"))
    }

    fn visit(
        path: String,
        before: Option<&Value>,
        after: Option<&Value>,
        out: &mut Vec<DiffEntry>,
    ) {
        match (before, after) {
            (Some(Value::Object(left)), Some(Value::Object(right))) => {
                let keys: BTreeSet<_> = left.keys().chain(right.keys()).collect();
                for key in keys {
                    visit(segment(&path, key), left.get(key), right.get(key), out);
                }
            }
            (Some(Value::Array(left)), Some(Value::Array(right))) => {
                for index in 0..left.len().max(right.len()) {
                    visit(
                        format!("{path}/{index}"),
                        left.get(index),
                        right.get(index),
                        out,
                    );
                }
            }
            _ if before != after => out.push(DiffEntry {
                path,
                before: before.cloned(),
                after: after.cloned(),
            }),
            _ => (),
        }
    }

    let before = serde_json::to_value(before).map_err(|_| EditError::Store)?;
    let after = serde_json::to_value(after).map_err(|_| EditError::Store)?;
    let mut entries = Vec::new();
    visit(String::new(), Some(&before), Some(&after), &mut entries);
    Ok(entries)
}

impl<S: DefinitionLifecycleStore> DefinitionService<S> {
    pub(super) fn state(&self) -> Result<DefinitionState, EditError> {
        self.store.load_state()?.ok_or(EditError::NotFound)
    }

    /// Create the initial source version once, including on concurrent requests.
    pub fn seed_if_absent(
        &self,
        document: &Document,
        actor: &str,
    ) -> Result<DefinitionState, EditError> {
        let audit = require_audit(actor, "seeded from source")?;
        let digest = digest(document)?;
        if let Some(state) = self.store.load_state()? {
            require_same_workflow(&state.document(None)?, document)?;
            return Ok(state);
        }
        match self.store.apply(from_source(
            None,
            document,
            digest,
            SourceOperation::Seed,
            audit,
        )?) {
            Err(EditError::Conflict) => {
                let state = self.state()?;
                require_same_workflow(&state.document(None)?, document)?;
                Ok(state)
            }
            other => other,
        }
    }

    /// Import a new source or compare it with the saved head. Force is version-guarded.
    pub fn import_definition(
        &self,
        document: &Document,
        mode: ImportMode<'_>,
        actor: &str,
    ) -> Result<ImportResult, EditError> {
        let audit = match mode {
            ImportMode::Check => require_audit(actor, "imported from source")?,
            ImportMode::Force {
                expected_version_id,
                reason,
            } => {
                if expected_version_id.trim().is_empty() {
                    return Err(EditError::InvalidInput);
                }
                require_audit(actor, reason)?
            }
        };
        let source_digest = digest(document)?;
        let state = match self.store.load_state()? {
            Some(state) => state,
            None if mode == ImportMode::Check => {
                match self.store.apply(from_source(
                    None,
                    document,
                    source_digest.clone(),
                    SourceOperation::Import,
                    audit.clone(),
                )?) {
                    Ok(state) => {
                        return Ok(ImportResult {
                            outcome: ImportOutcome::Seeded,
                            state,
                            diff: Vec::new(),
                        });
                    }
                    Err(EditError::Conflict) => self.state()?,
                    Err(error) => return Err(error),
                }
            }
            None => return Err(EditError::NotFound),
        };
        if let ImportMode::Force {
            expected_version_id,
            ..
        } = mode
            && expected_version_id != state.snapshot.current.id
        {
            return Err(EditError::Conflict);
        }
        let current = state.document(None)?;
        require_same_workflow(&current, document)?;
        let diff = structural_diff(&current, document)?;
        match mode {
            ImportMode::Check => Ok(ImportResult {
                outcome: if digest(&current)? == source_digest {
                    ImportOutcome::Unchanged
                } else {
                    ImportOutcome::Differs
                },
                state,
                diff,
            }),
            ImportMode::Force { .. } => {
                let state = self.store.apply(from_source(
                    Some(state.guard()),
                    document,
                    source_digest,
                    SourceOperation::ForceUpdate,
                    audit,
                )?)?;
                Ok(ImportResult {
                    outcome: ImportOutcome::ForceUpdated,
                    state,
                    diff,
                })
            }
        }
    }

    /// Observe all five drift outcomes without editing the saved head.
    pub fn inspect_source_drift(
        &self,
        source: impl FnOnce() -> Result<Document, SourceProblem>,
    ) -> Result<DriftReport, EditError> {
        let state = self.state()?;
        report(
            &state,
            &state.document(None)?,
            source().as_ref().map_err(|error| *error),
        )
    }

    /// Auto-import a valid changed source only if the exact untouched head remains current.
    pub fn sync_from_source_if_untouched(
        &self,
        source: impl FnOnce() -> Result<Document, SourceProblem>,
    ) -> Result<SourceSyncResult, EditError> {
        let state = self.state()?;
        let source = source();
        let report = report(
            &state,
            &state.document(None)?,
            source.as_ref().map_err(|error| *error),
        )?;
        if report.outcome != Drift::AutoSync {
            return Ok(SourceSyncResult {
                report,
                state,
                synced: false,
            });
        }
        let source = source.map_err(|_| EditError::InvalidInput)?;
        let source_digest = report
            .source_digest
            .clone()
            .ok_or(EditError::InvalidInput)?;
        let state = self.store.apply(from_source(
            Some(state.guard()),
            &source,
            source_digest,
            SourceOperation::AutoSync,
            require_audit(
                AUTO_SYNC_ACTOR,
                "auto-synced untouched definition from source",
            )?,
        )?)?;
        Ok(SourceSyncResult {
            report,
            state,
            synced: true,
        })
    }

    fn state_document(
        &self,
        state: &DefinitionState,
        version_id: Option<&str>,
    ) -> Result<Document, EditError> {
        match state.document(version_id) {
            Err(EditError::NotFound) => {
                let version_id = version_id.ok_or(EditError::NotFound)?;
                let revision = self
                    .store
                    .find_revision(version_id)?
                    .ok_or(EditError::NotFound)?;
                super::canonical_document(&revision.document)
            }
            result => result,
        }
    }

    /// Return the canonical current or selected saved definition.
    pub fn show(&self, version_id: Option<&str>) -> Result<Document, EditError> {
        self.state_document(&self.state()?, version_id)
    }

    /// Compare two saved versions, or one saved version and the resolved file source.
    pub fn diff(
        &self,
        before: DiffTarget<'_>,
        after: DiffTarget<'_>,
    ) -> Result<Vec<DiffEntry>, EditError> {
        let state = self.state()?;
        let document = |target| match target {
            DiffTarget::Current => state.document(None),
            DiffTarget::Version(id) => self.state_document(&state, Some(id)),
            DiffTarget::Source(document) => {
                document.validate().map_err(|_| EditError::InvalidInput)?;
                Ok(document.clone())
            }
        };
        let before = document(before)?;
        let after = document(after)?;
        require_same_workflow(&before, &after)?;
        structural_diff(&before, &after)
    }

    /// Retain the newest versions, head, active history row, file baseline and all pins.
    pub fn prune(
        &self,
        keep_recent: usize,
        actor: &str,
        reason: &str,
        dry_run: bool,
    ) -> Result<RetentionOutcome, EditError> {
        self.retain(keep_recent, require_audit(actor, reason)?, dry_run)
    }

    /// Remove unprotected history while preserving the head, active row, baseline and pins.
    pub fn purge_history(
        &self,
        actor: &str,
        reason: &str,
        dry_run: bool,
    ) -> Result<RetentionOutcome, EditError> {
        self.retain(0, require_audit(actor, reason)?, dry_run)
    }

    fn retain(
        &self,
        keep_recent: usize,
        audit: Audit,
        dry_run: bool,
    ) -> Result<RetentionOutcome, EditError> {
        let state = self.state()?;
        let active = state.snapshot.active_revision()?;
        let mut protected = state.pinned_versions.clone();
        protected.insert(state.snapshot.current.id.clone());
        protected.insert(active.id.clone());
        if let Some(base) = &state.last_source {
            protected.insert(base.version_id.clone());
        }
        protected.extend(
            state
                .snapshot
                .history
                .iter()
                .rev()
                .take(keep_recent)
                .map(|revision| revision.id.clone()),
        );
        let removed: BTreeSet<_> = state
            .snapshot
            .history
            .iter()
            .map(|revision| &revision.id)
            .filter(|id| !protected.contains(*id))
            .cloned()
            .collect();
        let state = if dry_run || removed.is_empty() {
            state
        } else {
            self.store.apply(ConditionalLifecycle {
                expected: Some(state.guard()),
                change: Change::RemoveVersions(removed.clone()),
                audit,
            })?
        };
        Ok(RetentionOutcome {
            state,
            removed,
            dry_run,
        })
    }
}
