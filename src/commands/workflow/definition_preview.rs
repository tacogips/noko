//! In-memory simulation of a single definition mutation.
use noko_registry::definition::service::{
    Change, ConditionalEdit, ConditionalLifecycle, DefinitionLifecycleStore, DefinitionSnapshot,
    DefinitionState, DefinitionStore, EditError, Revision, SourceBaseline, VersionGuard,
};
use std::sync::Mutex;

pub(super) struct Preview(pub Mutex<DefinitionState>);

impl DefinitionStore for Preview {
    fn load(&self) -> Result<DefinitionSnapshot, EditError> {
        Ok(self
            .0
            .lock()
            .map_err(|_| EditError::Store)?
            .snapshot
            .clone())
    }
    fn compare_and_write(
        &self,
        expected: &str,
        edit: ConditionalEdit,
    ) -> Result<DefinitionSnapshot, EditError> {
        let mut state = self.0.lock().map_err(|_| EditError::Store)?;
        if state.snapshot.current.id != expected {
            return Err(EditError::Conflict);
        }
        let cursor = edit.checked_cursor(&state.snapshot)?;
        state.generation += 1;
        let revision = Revision {
            id: format!("preview-{}", state.generation),
            document: edit.document,
        };
        if let Some(cursor) = cursor {
            state.snapshot.cursor = cursor;
        } else {
            let end = state.snapshot.cursor + 1;
            state.snapshot.history.truncate(end);
            state.snapshot.history.push(revision.clone());
            state.snapshot.cursor = state.snapshot.history.len() - 1;
        }
        state.snapshot.current = revision;
        Ok(state.snapshot.clone())
    }
}
impl DefinitionLifecycleStore for Preview {
    fn load_state(&self) -> Result<Option<DefinitionState>, EditError> {
        Ok(Some(self.0.lock().map_err(|_| EditError::Store)?.clone()))
    }
    fn apply(&self, mutation: ConditionalLifecycle) -> Result<DefinitionState, EditError> {
        let mut state = self.0.lock().map_err(|_| EditError::Store)?;
        let expected = Some(VersionGuard {
            version_id: state.snapshot.current.id.clone(),
            generation: state.generation,
        });
        if mutation.expected != expected {
            return Err(EditError::Conflict);
        }
        match mutation.change {
            Change::FromSource {
                document, digest, ..
            } => {
                state.generation += 1;
                let revision = Revision {
                    id: format!("preview-{}", state.generation),
                    document,
                };
                state.last_source = Some(SourceBaseline {
                    version_id: revision.id.clone(),
                    digest,
                });
                state.snapshot.history.push(revision.clone());
                state.snapshot.cursor = state.snapshot.history.len() - 1;
                state.snapshot.current = revision;
            }
            Change::RemoveVersions(removed) => {
                if removed.contains(&state.snapshot.active_revision()?.id) {
                    return Err(EditError::Conflict);
                }
                let cursor = state.snapshot.history[..state.snapshot.cursor]
                    .iter()
                    .filter(|r| !removed.contains(&r.id))
                    .count();
                state.snapshot.history.retain(|r| !removed.contains(&r.id));
                state.snapshot.cursor = cursor;
                state.generation += 1;
            }
        }
        Ok(state.clone())
    }
}

pub(super) enum PreviewOrStore {
    Preview(Preview),
    Store(noko_graphql::definition::sqlite::SqliteDefinitionStore),
}
impl PreviewOrStore {
    pub fn new(
        store: noko_graphql::definition::sqlite::SqliteDefinitionStore,
        state: Option<DefinitionState>,
    ) -> Self {
        match state {
            Some(state) => Self::Preview(Preview(Mutex::new(state))),
            None => Self::Store(store),
        }
    }
}
impl DefinitionStore for PreviewOrStore {
    fn load(&self) -> Result<DefinitionSnapshot, EditError> {
        match self {
            Self::Preview(p) => p.load(),
            Self::Store(s) => s.load(),
        }
    }
    fn find_revision(&self, id: &str) -> Result<Option<Revision>, EditError> {
        match self {
            Self::Preview(p) => p.find_revision(id),
            Self::Store(s) => s.find_revision(id),
        }
    }
    fn compare_and_write(
        &self,
        expected: &str,
        edit: ConditionalEdit,
    ) -> Result<DefinitionSnapshot, EditError> {
        match self {
            Self::Preview(p) => p.compare_and_write(expected, edit),
            Self::Store(s) => s.compare_and_write(expected, edit),
        }
    }
}
impl DefinitionLifecycleStore for PreviewOrStore {
    fn load_state(&self) -> Result<Option<DefinitionState>, EditError> {
        match self {
            Self::Preview(p) => p.load_state(),
            Self::Store(s) => s.load_state(),
        }
    }
    fn apply(&self, mutation: ConditionalLifecycle) -> Result<DefinitionState, EditError> {
        match self {
            Self::Preview(p) => p.apply(mutation),
            Self::Store(s) => s.apply(mutation),
        }
    }
}
