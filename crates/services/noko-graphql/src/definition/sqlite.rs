//! Transactional bridge between definition services and canonical SQLite history.
use std::{
    collections::BTreeSet,
    sync::{Arc, OnceLock},
};

use noko_registry::definition::service::{
    Change, ConditionalEdit, ConditionalLifecycle, DefinitionLifecycleStore, DefinitionSnapshot,
    DefinitionState, DefinitionStore, EditError, Revision, SourceBaseline, SourceOperation,
};
use noko_session::store::StoreError;
use noko_store_sqlite::{SqliteStore, Tx, definition_history as history};

/// The name and actor are resolved by the trusted host, never from a filesystem path.
pub struct SqliteDefinitionStore {
    pub store: Arc<SqliteStore>,
    pub name: String,
    pub actor: String,
    /// Required for ordinary edits; supplied by the client and validated by the host.
    pub expected_revision: Option<i64>,
    /// Optional retention applied atomically with the edit or source write.
    pub history_retention: Option<usize>,
    /// Request-local destination for the committed generation of a conditional edit.
    pub result_revision: Option<Arc<OnceLock<i32>>>,
}

fn conflict() -> StoreError {
    StoreError::InvalidHistory("definition conflict".into())
}
fn map_error(error: StoreError) -> EditError {
    match error {
        StoreError::InvalidHistory(ref message) if message == "definition conflict" => {
            EditError::Conflict
        }
        StoreError::NotFound => EditError::NotFound,
        _ => EditError::Store,
    }
}
fn id(value: &str) -> Result<i64, StoreError> {
    value
        .parse::<i64>()
        .ok()
        .filter(|id| *id > 0)
        .ok_or_else(conflict)
}
fn revision_for(tx: &Tx<'_>, name: &str, version: i64) -> Result<Option<Revision>, StoreError> {
    match history::reconstruct_for(tx, name, version) {
        Ok(document) => Ok(Some(Revision {
            id: version.to_string(),
            document,
        })),
        Err(StoreError::InvalidHistory(message))
            if message == "version belongs to another workflow"
                || message == "version does not belong to workflow" =>
        {
            Ok(None)
        }
        Err(error) => Err(error),
    }
}
fn state(tx: &Tx<'_>, name: &str) -> Result<Option<DefinitionState>, StoreError> {
    let Some(head) = history::head(tx, name)? else {
        return Ok(None);
    };
    let (ids, cursor) = history::history_with_redo(tx, name)?;
    let mut revisions = Vec::with_capacity(ids.len());
    for version in ids {
        revisions.push(Revision {
            id: version.to_string(),
            document: history::reconstruct_for(tx, name, version)?,
        });
    }
    let current = Revision {
        id: head.to_string(),
        document: history::reconstruct_for(tx, name, head)?,
    };
    let last_source = history::source_baseline(tx, name)?.map(|(version, digest)| SourceBaseline {
        version_id: version.to_string(),
        digest,
    });
    let pinned_versions = history::pinned_for(tx, name)?
        .into_iter()
        .map(|version| version.to_string())
        .collect();
    let generation = u64::try_from(history::revision(tx, name)?).map_err(|_| conflict())?;
    Ok(Some(DefinitionState {
        snapshot: DefinitionSnapshot {
            current,
            history: revisions,
            cursor,
        },
        last_source,
        pinned_versions,
        generation,
    }))
}

fn apply_mutation_retention(
    tx: &Tx<'_>,
    name: &str,
    actor: &str,
    keep_recent: usize,
) -> Result<(), StoreError> {
    let state = state(tx, name)?.ok_or_else(conflict)?;
    let active = state
        .snapshot
        .history
        .get(state.snapshot.cursor)
        .ok_or_else(conflict)?;
    let mut protected = state.pinned_versions.clone();
    protected.insert(state.snapshot.current.id.clone());
    protected.insert(active.id.clone());
    if let Some(baseline) = &state.last_source {
        protected.insert(baseline.version_id.clone());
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
    let remove = state
        .snapshot
        .history
        .iter()
        .filter(|revision| !protected.contains(&revision.id))
        .map(|revision| id(&revision.id))
        .collect::<Result<BTreeSet<_>, _>>()?;
    if !remove.is_empty() {
        history::remove_owned_versions(tx, name, &remove)?;
        let head = history::head(tx, name)?.ok_or_else(conflict)?;
        history::record_audit(tx, name, head, actor, "import retention", "retention")?;
    }
    Ok(())
}

impl DefinitionStore for SqliteDefinitionStore {
    fn load(&self) -> Result<DefinitionSnapshot, EditError> {
        self.load_state()?
            .map(|state| state.snapshot)
            .ok_or(EditError::NotFound)
    }
    fn find_revision(&self, version: &str) -> Result<Option<Revision>, EditError> {
        let version = id(version).map_err(map_error)?;
        self.store
            .transaction(|tx| revision_for(tx, &self.name, version))
            .map_err(map_error)
    }
    fn compare_and_write(
        &self,
        expected: &str,
        edit: ConditionalEdit,
    ) -> Result<DefinitionSnapshot, EditError> {
        let expected = id(expected).map_err(map_error)?;
        let generation = self.expected_revision.ok_or(EditError::Conflict)?;
        let (snapshot, result_revision) = self
            .store
            .immediate_transaction(|tx| {
                history::require_revision(tx, &self.name, generation).map_err(|_| conflict())?;
                let before = state(tx, &self.name)?.ok_or_else(conflict)?;
                if before.snapshot.current.id != expected.to_string() {
                    return Err(conflict());
                }
                let movement = edit
                    .checked_cursor_with(&before.snapshot, |version| {
                        let version = id(version).map_err(map_error)?;
                        revision_for(tx, &self.name, version).map_err(map_error)
                    })
                    .map_err(|error| match error {
                        EditError::Store => StoreError::Backend("revision lookup failed".into()),
                        _ => conflict(),
                    })?;
                let version = match movement {
                    Some(cursor) if cursor.checked_add(1) == Some(before.snapshot.cursor) => {
                        history::undo_if_head(tx, &self.name, expected)?.ok_or_else(conflict)?
                    }
                    Some(cursor) if before.snapshot.cursor.checked_add(1) == Some(cursor) => {
                        history::redo_if_head(tx, &self.name, expected)?.ok_or_else(conflict)?
                    }
                    Some(_) => return Err(conflict()),
                    None => {
                        history::commit_if_head(tx, &self.name, Some(expected), &edit.document)?
                    }
                };
                history::record_audit(
                    tx,
                    &self.name,
                    version,
                    &self.actor,
                    &edit.reason,
                    edit.operation(),
                )?;
                if let Some(keep_recent) = self.history_retention {
                    apply_mutation_retention(tx, &self.name, &self.actor, keep_recent)?;
                }
                let result = state(tx, &self.name)?.ok_or_else(conflict)?;
                let generation = self
                    .result_revision
                    .as_ref()
                    .map(|_| i32::try_from(result.generation).map_err(|_| conflict()))
                    .transpose()?;
                Ok((result.snapshot, generation))
            })
            .map_err(map_error)?;
        if let (Some(destination), Some(generation)) = (&self.result_revision, result_revision) {
            let _ = destination.set(generation);
        }
        Ok(snapshot)
    }
}

impl DefinitionLifecycleStore for SqliteDefinitionStore {
    fn load_state(&self) -> Result<Option<DefinitionState>, EditError> {
        self.store
            .transaction(|tx| state(tx, &self.name))
            .map_err(map_error)
    }
    fn apply(&self, mutation: ConditionalLifecycle) -> Result<DefinitionState, EditError> {
        self.store
            .immediate_transaction(|tx| {
                let current = state(tx, &self.name)?;
                match (&mutation.expected, &current) {
                    (None, None) => {}
                    (Some(guard), Some(state))
                        if guard.version_id == state.snapshot.current.id
                            && guard.generation == state.generation => {}
                    _ => return Err(conflict()),
                }
                if let Some(revision) = self.expected_revision {
                    history::require_revision(tx, &self.name, revision).map_err(|_| conflict())?;
                }
                match mutation.change {
                    Change::FromSource {
                        document,
                        digest,
                        operation,
                    } => {
                        let old = current
                            .as_ref()
                            .map(|state| id(&state.snapshot.current.id))
                            .transpose()?;
                        let version = history::commit_if_head(tx, &self.name, old, &document)?;
                        let operation = match operation {
                            SourceOperation::Seed => "seed",
                            SourceOperation::Import => "import",
                            SourceOperation::ForceUpdate => "force",
                            SourceOperation::AutoSync => "auto_sync",
                        };
                        history::record_source(
                            tx,
                            &self.name,
                            version,
                            &digest,
                            &mutation.audit.actor,
                            &mutation.audit.reason,
                            operation,
                        )?;
                        if let Some(keep_recent) = self.history_retention {
                            apply_mutation_retention(
                                tx,
                                &self.name,
                                &mutation.audit.actor,
                                keep_recent,
                            )?;
                        }
                    }
                    Change::RemoveVersions(versions) => {
                        let versions = versions
                            .iter()
                            .map(|version| id(version))
                            .collect::<Result<BTreeSet<_>, _>>()?;
                        history::remove_owned_versions(tx, &self.name, &versions)?;
                        let head = history::head(tx, &self.name)?.ok_or_else(conflict)?;
                        history::record_audit(
                            tx,
                            &self.name,
                            head,
                            &mutation.audit.actor,
                            &mutation.audit.reason,
                            "retention",
                        )?;
                    }
                }
                state(tx, &self.name)?.ok_or_else(conflict)
            })
            .map_err(map_error)
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use noko_registry::definition::service::DefinitionService;
    use serde_json::json;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn edit_captures_its_committed_generation_including_retention() {
        let directory =
            std::env::temp_dir().join(format!("noko-definition-revision-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&directory).unwrap();
        std::fs::set_permissions(&directory, std::fs::Permissions::from_mode(0o700)).unwrap();
        let directory = directory.canonicalize().unwrap();
        let store = Arc::new(SqliteStore::from_database(
            noko_store_sqlite::schema::open(&directory).unwrap(),
        ));
        let (head, before) = store
            .immediate_transaction(|tx| {
                let head = history::commit(tx, "workflow", &json!({"runtime": {"prompt": "old"}}))?;
                Ok((head, history::revision(tx, "workflow")?))
            })
            .unwrap();
        let captured = Arc::new(OnceLock::new());
        let service = DefinitionService::new(SqliteDefinitionStore {
            store: Arc::clone(&store),
            name: "workflow".into(),
            actor: "trusted".into(),
            expected_revision: Some(before),
            history_retention: Some(0),
            result_revision: Some(Arc::clone(&captured)),
        });
        let edited = service
            .update_prompt(&head.to_string(), "edit", "new")
            .unwrap();
        let committed = store
            .transaction(|tx| history::revision(tx, "workflow"))
            .unwrap();
        assert!(committed > before + 1);
        assert_eq!(captured.get().copied().map(i64::from), Some(committed));
        assert_eq!(edited.history.len(), 1);

        let edited_id = edited.current.id.parse().unwrap();
        let later = store
            .immediate_transaction(|tx| {
                history::pin_version(tx, "session", edited_id)?;
                history::revision(tx, "workflow")
            })
            .unwrap();
        assert!(later > committed);
        assert_eq!(captured.get().copied().map(i64::from), Some(committed));
        drop(service);
        drop(store);
        std::fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn restores_owned_branch_and_rejects_stale_pin_generation() {
        let directory =
            std::env::temp_dir().join(format!("noko-definition-bridge-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&directory).unwrap();
        std::fs::set_permissions(&directory, std::fs::Permissions::from_mode(0o700)).unwrap();
        let directory = directory.canonicalize().unwrap();
        let store = Arc::new(SqliteStore::from_database(
            noko_store_sqlite::schema::open(&directory).unwrap(),
        ));
        let (branch, head, generation) = store
            .immediate_transaction(|tx| {
                let first =
                    history::commit(tx, "workflow", &json!({"runtime": {"prompt": "first"}}))?;
                let branch =
                    history::commit(tx, "workflow", &json!({"runtime": {"prompt": "branch"}}))?;
                assert_eq!(history::undo(tx, "workflow")?, Some(first));
                let head =
                    history::commit(tx, "workflow", &json!({"runtime": {"prompt": "head"}}))?;
                Ok((branch, head, history::revision(tx, "workflow")?))
            })
            .unwrap();
        let adapter = SqliteDefinitionStore {
            store: Arc::clone(&store),
            name: "workflow".into(),
            actor: "trusted".into(),
            expected_revision: Some(generation),
            history_retention: None,
            result_revision: None,
        };
        let service = DefinitionService::new(adapter);
        let restored = service
            .restore(&head.to_string(), "restore", &branch.to_string())
            .unwrap();
        assert_eq!(restored.current.document["runtime"]["prompt"], "branch");
        let stale_revision = store
            .transaction(|tx| history::revision(tx, "workflow"))
            .unwrap();
        store
            .immediate_transaction(|tx| history::pin_version(tx, "session", branch))
            .unwrap();
        let rejected_revision = Arc::new(OnceLock::new());
        let stale = DefinitionService::new(SqliteDefinitionStore {
            store: Arc::clone(&store),
            name: "workflow".into(),
            actor: "trusted".into(),
            expected_revision: Some(stale_revision),
            history_retention: None,
            result_revision: Some(Arc::clone(&rejected_revision)),
        });
        assert_eq!(
            stale.update_prompt(&restored.current.id, "edit", "new"),
            Err(EditError::Conflict)
        );
        assert!(rejected_revision.get().is_none());
        drop(stale);
        drop(service);
        drop(store);
        std::fs::remove_dir_all(directory).unwrap();
    }
}
