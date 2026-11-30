//! Consumer-side storage contract for revision-checked definition edits.
mod export;
mod lifecycle;

pub use export::{AtomicSourceExporter, ExportError, ExportFile, ExportTarget};
pub use lifecycle::{
    Audit, Change, ConditionalLifecycle, DefinitionLifecycleStore, DefinitionState, DiffEntry,
    DiffTarget, DriftReport, ImportMode, ImportOutcome, ImportResult, RetentionOutcome,
    SourceBaseline, SourceOperation, SourceSyncResult, VersionGuard,
};

use super::{
    Document,
    patch::{self, Operation},
};
use crate::bundle::{loader::AuthoredOverlay, resolved::ResolvedBundle};
use serde_json::Value;
use std::collections::BTreeMap;

/// A previously saved document in chronological order.
#[derive(Debug, Clone, PartialEq)]
pub struct Revision {
    pub id: String,
    pub document: Value,
}
/// A consistent store snapshot.
#[derive(Debug, Clone, PartialEq)]
pub struct DefinitionSnapshot {
    pub current: Revision,
    pub history: Vec<Revision>,
    pub cursor: usize,
}
impl DefinitionSnapshot {
    /// Resolve the active history row, including when a navigation save has a new head ID.
    pub fn active_revision(&self) -> Result<&Revision, EditError> {
        self.history
            .get(self.cursor)
            .filter(|revision| revision.document == self.current.document)
            .ok_or(EditError::Store)
    }
}

#[derive(Debug, Clone, PartialEq)]
struct HistoryMove {
    from_index: usize,
    from_id: String,
    to_index: usize,
    to_id: String,
}

#[derive(Debug, Clone, PartialEq)]
enum HistoryEdit {
    Append,
    Restore(String),
    Navigate(HistoryMove),
}

/// A conditional edit to be applied atomically by the store.
#[derive(Debug, Clone, PartialEq)]
pub struct ConditionalEdit {
    pub document: Value,
    pub reason: String,
    history: HistoryEdit,
}

impl ConditionalEdit {
    /// Operation recorded by a durable store for this edit.
    pub fn operation(&self) -> &'static str {
        match &self.history {
            HistoryEdit::Append => "edit",
            HistoryEdit::Restore(_) => "restore",
            HistoryEdit::Navigate(movement) if movement.to_index < movement.from_index => "undo",
            HistoryEdit::Navigate(_) => "redo",
        }
    }
    /// Verify any referenced history rows against the store's current snapshot
    /// in the transaction that compares and writes the head. None appends a revision.
    pub fn checked_cursor(&self, current: &DefinitionSnapshot) -> Result<Option<usize>, EditError> {
        self.checked_cursor_with(current, |_| Ok(None))
    }

    /// Like `checked_cursor`, additionally resolving owned off-branch revisions
    /// in the same transaction that will commit the edit.
    pub fn checked_cursor_with(
        &self,
        current: &DefinitionSnapshot,
        lookup: impl FnOnce(&str) -> Result<Option<Revision>, EditError>,
    ) -> Result<Option<usize>, EditError> {
        let movement = match &self.history {
            HistoryEdit::Append => return Ok(None),
            HistoryEdit::Restore(source_id) => {
                let source = current
                    .history
                    .iter()
                    .find(|revision| &revision.id == source_id)
                    .cloned();
                let source = match source {
                    Some(source) => Some(source),
                    None => lookup(source_id)?,
                };
                if source.is_some_and(|revision| revision.document == self.document) {
                    return Ok(None);
                }
                return Err(EditError::Conflict);
            }
            HistoryEdit::Navigate(movement) => movement,
        };
        if current.cursor != movement.from_index
            || current.active_revision()?.id != movement.from_id
            || !current
                .history
                .get(movement.to_index)
                .is_some_and(|target| {
                    target.id == movement.to_id && target.document == self.document
                })
        {
            return Err(EditError::Conflict);
        }
        Ok(Some(movement.to_index))
    }
}
/// Errors surfaced by definition mutations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EditError {
    InvalidInput,
    Conflict,
    NotFound,
    Store,
}
/// Storage adapter. In one transaction, `compare_and_write` must compare
/// the head version, call `ConditionalEdit::checked_cursor` against that same
/// snapshot, and commit the document, new version and history or cursor change.
pub trait DefinitionStore {
    fn load(&self) -> Result<DefinitionSnapshot, EditError>;
    /// Resolve a revision owned by this definition, including abandoned branches.
    fn find_revision(&self, id: &str) -> Result<Option<Revision>, EditError> {
        Ok(self
            .load()?
            .history
            .into_iter()
            .find(|revision| revision.id == id))
    }
    fn compare_and_write(
        &self,
        expected_version_id: &str,
        edit: ConditionalEdit,
    ) -> Result<DefinitionSnapshot, EditError>;
}
/// Definition service using an injected transactional store.
pub struct DefinitionService<S> {
    store: S,
    authored_resolver: Option<Box<AuthoredResolver>>,
}

type AuthoredResolver = dyn Fn(AuthoredOverlay) -> Result<ResolvedBundle, EditError> + Send + Sync;
impl<S: DefinitionStore> DefinitionService<S> {
    pub fn new(store: S) -> Self {
        Self {
            store,
            authored_resolver: None,
        }
    }
    /// Bind canonical authoring edits to the existing bundle and overlay resolver.
    pub fn with_authored_resolver(
        mut self,
        resolve: impl Fn(AuthoredOverlay) -> Result<ResolvedBundle, EditError> + Send + Sync + 'static,
    ) -> Self {
        self.authored_resolver = Some(Box::new(resolve));
        self
    }

    fn rebuild_authored(
        &self,
        before: &Document,
        files: BTreeMap<String, String>,
    ) -> Result<Value, EditError> {
        let resolve = self
            .authored_resolver
            .as_ref()
            .ok_or(EditError::InvalidInput)?;
        let overlay = Document::overlay(files.clone()).map_err(|_| EditError::InvalidInput)?;
        let bundle = resolve(overlay)?;
        let rebuilt = Document::from_bundle(&bundle).map_err(|_| EditError::InvalidInput)?;
        if rebuilt.runtime.workflow.id != before.runtime.workflow.id
            || rebuilt.authored_files != files
        {
            return Err(EditError::InvalidInput);
        }
        rebuilt.validate().map_err(|_| EditError::InvalidInput)?;
        serde_json::to_value(rebuilt).map_err(|_| EditError::InvalidInput)
    }

    fn edit<F>(
        &self,
        expected: &str,
        reason: &str,
        build: F,
    ) -> Result<DefinitionSnapshot, EditError>
    where
        F: FnOnce(&DefinitionSnapshot) -> Result<(Value, HistoryEdit), EditError>,
    {
        if reason.trim().is_empty() || expected.is_empty() {
            return Err(EditError::InvalidInput);
        }
        let snapshot = self.store.load()?;
        if snapshot.current.id != expected {
            return Err(EditError::Conflict);
        }
        let (document, history) = build(&snapshot)?;
        self.store.compare_and_write(
            expected,
            ConditionalEdit {
                document,
                reason: reason.to_owned(),
                history,
            },
        )
    }
    /// Apply a patch atomically if the version is current. Version 1 documents
    /// are patched through their authored file view, then resolved from the
    /// complete edited overlay before the store is called.
    pub fn update(
        &self,
        expected: &str,
        reason: &str,
        operations: &[Operation],
    ) -> Result<DefinitionSnapshot, EditError> {
        self.edit(expected, reason, |snapshot| {
            if snapshot.current.document.get("formatVersion").is_some() {
                let document = canonical_document(&snapshot.current.document)?;
                let mut view = document
                    .authored_view()
                    .map_err(|_| EditError::InvalidInput)?;
                patch::apply(&mut view, operations).map_err(|_| EditError::InvalidInput)?;
                let files = Document::files_from_view(&view, &document.authored_files)
                    .map_err(|_| EditError::InvalidInput)?;
                return Ok((
                    self.rebuild_authored(&document, files)?,
                    HistoryEdit::Append,
                ));
            }
            let mut value = snapshot.current.document.clone();
            patch::apply(&mut value, operations).map_err(|_| EditError::InvalidInput)?;
            Ok((value, HistoryEdit::Append))
        })
    }
    /// Replace the prompt for a single local authored node in a v1 document.
    /// Older stored documents retain their runtime prompt operation.
    pub fn update_prompt(
        &self,
        expected: &str,
        reason: &str,
        prompt: &str,
    ) -> Result<DefinitionSnapshot, EditError> {
        self.edit(expected, reason, |snapshot| {
            if snapshot.current.document.get("formatVersion").is_some() {
                return Ok((
                    self.rebuild_prompt(&snapshot.current.document, None, prompt)?,
                    HistoryEdit::Append,
                ));
            }
            let mut value = snapshot.current.document.clone();
            let runtime = value
                .get_mut("runtime")
                .and_then(Value::as_object_mut)
                .ok_or(EditError::InvalidInput)?;
            runtime.insert("prompt".into(), Value::String(prompt.into()));
            Ok((value, HistoryEdit::Append))
        })
    }
    /// Update a specific locally authored node's prompt in a canonical document.
    pub fn update_node_prompt(
        &self,
        expected: &str,
        reason: &str,
        node_id: &str,
        prompt: &str,
    ) -> Result<DefinitionSnapshot, EditError> {
        self.edit(expected, reason, |snapshot| {
            Ok((
                self.rebuild_prompt(&snapshot.current.document, Some(node_id), prompt)?,
                HistoryEdit::Append,
            ))
        })
    }

    fn rebuild_prompt(
        &self,
        value: &Value,
        node_id: Option<&str>,
        prompt: &str,
    ) -> Result<Value, EditError> {
        let document = canonical_document(value)?;
        let files = document
            .prompt_update(node_id, prompt)
            .map_err(|_| EditError::InvalidInput)?;
        self.rebuild_authored(&document, files)
    }

    /// Restore a revision from history.
    pub fn restore(
        &self,
        expected: &str,
        reason: &str,
        revision_id: &str,
    ) -> Result<DefinitionSnapshot, EditError> {
        self.edit(expected, reason, |_| {
            self.store
                .find_revision(revision_id)?
                .map(|revision| (revision.document, HistoryEdit::Restore(revision.id)))
                .ok_or(EditError::NotFound)
        })
    }
    /// Move to the preceding revision in the store's ordered history.
    pub fn undo(&self, expected: &str, reason: &str) -> Result<DefinitionSnapshot, EditError> {
        self.navigate(expected, reason, |cursor| cursor.checked_sub(1))
    }
    /// Move to the next revision in the store's ordered history.
    pub fn redo(&self, expected: &str, reason: &str) -> Result<DefinitionSnapshot, EditError> {
        self.navigate(expected, reason, |cursor| cursor.checked_add(1))
    }

    fn navigate(
        &self,
        expected: &str,
        reason: &str,
        next: impl FnOnce(usize) -> Option<usize>,
    ) -> Result<DefinitionSnapshot, EditError> {
        self.edit(expected, reason, |snapshot| {
            let active = snapshot.active_revision()?;
            let index = next(snapshot.cursor).ok_or(EditError::NotFound)?;
            let revision = snapshot.history.get(index).ok_or(EditError::NotFound)?;
            Ok((
                revision.document.clone(),
                HistoryEdit::Navigate(HistoryMove {
                    from_index: snapshot.cursor,
                    from_id: active.id.clone(),
                    to_index: index,
                    to_id: revision.id.clone(),
                }),
            ))
        })
    }
}

fn canonical_document(value: &Value) -> Result<Document, EditError> {
    let document: Document = serde_json::from_value(value.clone()).map_err(|_| EditError::Store)?;
    document.validate().map_err(|_| EditError::Store)?;
    Ok(document)
}
