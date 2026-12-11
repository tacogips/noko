//! Isolated workflow definition operations backed by transactional history.
pub mod host;
pub mod sqlite;
use std::sync::{Arc, OnceLock};

use async_graphql::{Context, InputObject, Object, SimpleObject};
use noko_registry::{
    bundle::{loader::AuthoredOverlay, resolved::ResolvedBundle},
    definition::{
        Document,
        patch::Operation,
        service::{
            AtomicSourceExporter, DefinitionService, DefinitionStore, EditError, ExportTarget,
            ImportMode, ImportOutcome,
        },
    },
};
use noko_store_sqlite::{SqliteStore, definition_history as history};
use serde_json::Value;

use crate::Scope;

fn sorted_json(value: &Value) -> serde_json::Result<String> {
    let mut value = value.clone();
    value.sort_all_objects();
    serde_json::to_string(&value)
}

/// Authenticated identity and authority, inserted by the host into request data.
#[derive(Clone)]
pub struct DefinitionPrincipal {
    pub id: String,
    pub scope: Scope,
}

/// Host authority resolves opaque workflow identifiers and projects stored values.
/// Implementations must not interpret a client-supplied name as a filesystem path.
pub trait DefinitionAuthority: Send + Sync + 'static {
    fn resolve(&self, principal: &DefinitionPrincipal, name: &str) -> Option<String>;
    /// Load a host-authorized source with authored capture enabled.
    fn source(&self, _principal: &DefinitionPrincipal, _key: &str) -> Option<ResolvedBundle> {
        None
    }
    fn project(&self, principal: &DefinitionPrincipal, document: &Value) -> Option<Value>;
    /// Project sensitive audit fields; absence denies the history request.
    fn project_audit(
        &self,
        _principal: &DefinitionPrincipal,
        _actor: &str,
        _reason: &str,
    ) -> Option<(String, String)> {
        None
    }
    fn validate(&self, key: &str, document: &Value) -> bool;
    /// Resolve a complete edited overlay using host-authorized bundle dependencies.
    fn overlay(&self, _key: &str, _overlay: AuthoredOverlay) -> Option<ResolvedBundle> {
        None
    }
    /// Return a pinned authorized source and whole-tree transactional exporter.
    fn export_source(
        &self,
        _principal: &DefinitionPrincipal,
        _key: &str,
    ) -> Option<(&noko_fsafe::Root, &dyn AtomicSourceExporter)> {
        None
    }
    /// Rebuild authored and normalized data using a host-owned bundle resolver.
    fn edit(&self, key: &str, document: &Value, edit: DefinitionEdit<'_>) -> Option<Value>;
}

/// Authoring request passed to the trusted host resolver.
pub enum DefinitionEdit<'a> {
    Patch(&'a str),
    Prompt {
        node_id: &'a str,
        field: &'a str,
        text: &'a str,
    },
}

/// Host-injected, durable history provider.
pub struct DefinitionProvider {
    store: Arc<SqliteStore>,
    authority: Arc<dyn DefinitionAuthority>,
}
impl DefinitionProvider {
    #[must_use]
    pub fn new(store: Arc<SqliteStore>, authority: Arc<dyn DefinitionAuthority>) -> Self {
        Self { store, authority }
    }
    fn key(
        &self,
        ctx: &Context<'_>,
        name: &str,
        scope: Scope,
    ) -> async_graphql::Result<(DefinitionPrincipal, String)> {
        let principal = ctx.data::<DefinitionPrincipal>()?.clone();
        if !principal.scope.allows(scope) {
            return Err("scope_insufficient".into());
        }
        let key = self
            .authority
            .resolve(&principal, name)
            .filter(|key| !key.is_empty())
            .ok_or("workflow_not_found")?;
        Ok((principal, key))
    }
    fn output(
        &self,
        principal: &DefinitionPrincipal,
        version: i64,
        revision: i64,
        value: &Value,
    ) -> async_graphql::Result<DefinitionVersion> {
        let value = self
            .authority
            .project(principal, value)
            .ok_or("projection_failed")?;
        Ok(DefinitionVersion {
            version_id: version.to_string(),
            revision: i32::try_from(revision).map_err(|_| "revision_out_of_range")?,
            document_json: sorted_json(&value).map_err(|_| "projection_failed")?,
        })
    }
}

/// A projected stored definition and its concurrency tokens.
#[derive(SimpleObject)]
#[graphql(name = "WorkflowDefinitionVersion")]
pub struct DefinitionVersion {
    pub version_id: String,
    pub revision: i32,
    pub document_json: String,
}
/// Persisted and host-projected audit event.
#[derive(SimpleObject)]
pub struct DefinitionAuditRecord {
    pub audit_id: String,
    pub workflow_name: String,
    pub version_id: String,
    pub operation: String,
    pub actor: String,
    pub reason: String,
    pub created_at: Option<String>,
    pub retained: bool,
}
/// A change between projected definitions.
#[derive(SimpleObject)]
#[graphql(name = "WorkflowDefinitionDiffEntry")]
pub struct DefinitionDiffEntry {
    pub path: String,
    pub op: String,
    pub before: Option<String>,
    pub after: Option<String>,
}
/// A fenced workflow definition navigation request.
#[derive(InputObject)]
pub struct DefinitionNavigationInput {
    pub workflow_name: String,
    pub expected_version_id: String,
    pub expected_revision: i32,
    pub version_id: Option<String>,
    pub reason: Option<String>,
}
/// A fenced patch or authored prompt edit.
#[derive(InputObject)]
pub struct DefinitionUpdateInput {
    pub workflow_name: String,
    pub expected_version_id: String,
    pub expected_revision: i32,
    pub patch_json: Option<String>,
    pub node_id: Option<String>,
    pub field: Option<String>,
    pub text: Option<String>,
    pub reason: Option<String>,
}
/// Import a canonical source selected by the host, with an optional concurrency fence.
#[derive(InputObject)]
pub struct DefinitionImportInput {
    pub workflow_name: String,
    pub force: Option<bool>,
    pub expected_version_id: Option<String>,
    pub expected_revision: Option<i32>,
    pub reason: Option<String>,
    pub history_retention: Option<i32>,
}

/// Result of a source import or comparison.
#[derive(SimpleObject)]
pub struct DefinitionImportPayload {
    pub outcome: String,
    pub version: DefinitionVersion,
    pub diff: Vec<DefinitionDiffEntry>,
}

/// Export a saved version, optionally publishing it to an authorized source.
#[derive(InputObject)]
pub struct DefinitionExportInput {
    pub workflow_name: String,
    pub version_id: Option<String>,
    pub write_to_source: Option<bool>,
}

#[derive(SimpleObject)]
pub struct DefinitionExportFile {
    pub path: String,
    pub content: String,
}

#[derive(SimpleObject)]
pub struct DefinitionExportPayload {
    pub files: Vec<DefinitionExportFile>,
    pub wrote_to_source: bool,
}

/// Result of a committed navigation.
#[derive(SimpleObject)]
pub struct DefinitionNavigationPayload {
    pub version: DefinitionVersion,
}

/// The definition query roots, mounted by an explicit fixture or host schema.
pub struct DefinitionQuery(pub Arc<DefinitionProvider>);
/// The definition mutation roots, mounted by an explicit fixture or host schema.
pub struct DefinitionMutation(pub Arc<DefinitionProvider>);

fn version_id(value: &str) -> async_graphql::Result<i64> {
    value
        .parse::<i64>()
        .ok()
        .filter(|value| *value > 0)
        .ok_or_else(|| "invalid_version".into())
}
fn internal(_: impl std::fmt::Display) -> async_graphql::Error {
    "definition_unavailable".into()
}

#[Object]
impl DefinitionQuery {
    async fn workflow_definition_history(
        &self,
        ctx: &Context<'_>,
        workflow_name: String,
        node_id: Option<String>,
        limit: Option<i32>,
        store_scope: Option<String>,
    ) -> async_graphql::Result<Vec<DefinitionAuditRecord>> {
        let (principal, key) = self.0.key(ctx, &workflow_name, Scope::Read)?;
        if node_id.is_some() || store_scope.is_some() {
            return Err("definition_unavailable".into());
        }
        let limit = usize::try_from(limit.unwrap_or(100)).map_err(|_| "invalid_limit")?;
        if limit > 1000 {
            return Err("invalid_limit".into());
        }
        let records = self
            .0
            .store
            .transaction(|tx| history::audit_records(tx, &key, limit))
            .map_err(internal)?;
        records
            .into_iter()
            .map(|record| {
                let (actor, reason) = self
                    .0
                    .authority
                    .project_audit(&principal, &record.actor, &record.reason)
                    .ok_or("projection_failed")?;
                Ok(DefinitionAuditRecord {
                    audit_id: record.id.to_string(),
                    workflow_name: workflow_name.clone(),
                    version_id: record.version_id.to_string(),
                    operation: record.operation,
                    actor,
                    reason,
                    created_at: record.created_at,
                    retained: record.retained,
                })
            })
            .collect()
    }
    async fn workflow_definition(
        &self,
        ctx: &Context<'_>,
        workflow_name: String,
        version_id: Option<String>,
        store_scope: Option<String>,
    ) -> async_graphql::Result<Option<DefinitionVersion>> {
        let (principal, key) = self.0.key(ctx, &workflow_name, Scope::Read)?;
        if store_scope.is_some() {
            return Err("definition_unavailable".into());
        }
        let wanted = version_id.as_deref().map(version_id_parse).transpose()?;
        let result = self
            .0
            .store
            .transaction(|tx| {
                let Some(id) = wanted.or(history::head(tx, &key)?) else {
                    return Ok(None);
                };
                let value = history::reconstruct_for(tx, &key, id)?;
                Ok(Some((id, history::revision(tx, &key)?, value)))
            })
            .map_err(internal)?;
        result
            .map(|(id, revision, value)| self.0.output(&principal, id, revision, &value))
            .transpose()
    }
    async fn workflow_definition_diff(
        &self,
        ctx: &Context<'_>,
        workflow_name: String,
        from_version_id: Option<String>,
        to_version_id: Option<String>,
        against_file: Option<bool>,
        store_scope: Option<String>,
    ) -> async_graphql::Result<Vec<DefinitionDiffEntry>> {
        let (principal, key) = self.0.key(ctx, &workflow_name, Scope::Read)?;
        if store_scope.is_some() {
            return Err("definition_unavailable".into());
        }
        let from = from_version_id.as_deref().map(version_id).transpose()?;
        let to = to_version_id.as_deref().map(version_id).transpose()?;
        let source_needed = to.is_none() && (against_file.unwrap_or(false) || from.is_none());
        let (before, saved_after) = self
            .0
            .store
            .transaction(|tx| {
                let current =
                    history::head(tx, &key)?.ok_or(noko_session::store::StoreError::NotFound)?;
                let before = history::reconstruct_for(tx, &key, from.unwrap_or(current))?;
                let after = if source_needed {
                    None
                } else {
                    Some(history::reconstruct_for(tx, &key, to.unwrap_or(current))?)
                };
                Ok((before, after))
            })
            .map_err(internal)?;
        let after = match saved_after {
            Some(value) => value,
            None => {
                let source = self
                    .0
                    .authority
                    .source(&principal, &key)
                    .ok_or("definition_unavailable")?;
                let document = Document::from_bundle(&source).map_err(internal)?;
                let value = serde_json::to_value(document).map_err(internal)?;
                if !self.0.authority.validate(&key, &value) {
                    return Err("definition_unavailable".into());
                }
                value
            }
        };
        let before = self
            .0
            .authority
            .project(&principal, &before)
            .ok_or("projection_failed")?;
        let after = self
            .0
            .authority
            .project(&principal, &after)
            .ok_or("projection_failed")?;
        let mut changes = Vec::new();
        diff_values("", Some(&before), Some(&after), &mut changes)?;
        Ok(changes)
    }
}
fn version_id_parse(value: &str) -> async_graphql::Result<i64> {
    version_id(value)
}
fn diff_values(
    path: &str,
    before: Option<&Value>,
    after: Option<&Value>,
    out: &mut Vec<DefinitionDiffEntry>,
) -> async_graphql::Result<()> {
    if before == after {
        return Ok(());
    }
    if let (Some(Value::Object(a)), Some(Value::Object(b))) = (before, after) {
        let keys: std::collections::BTreeSet<_> = a.keys().chain(b.keys()).collect();
        for key in keys {
            let escaped = key.replace('~', "~0").replace('/', "~1");
            diff_values(&format!("{path}/{escaped}"), a.get(key), b.get(key), out)?;
        }
    } else {
        out.push(DefinitionDiffEntry {
            path: path.to_owned(),
            op: if before.is_none() {
                "add"
            } else if after.is_none() {
                "remove"
            } else {
                "replace"
            }
            .into(),
            before: before.map(sorted_json).transpose().map_err(internal)?,
            after: after.map(sorted_json).transpose().map_err(internal)?,
        });
    }
    Ok(())
}

fn patch_operations(text: &str) -> async_graphql::Result<Vec<Operation>> {
    if text.len() > 1024 * 1024 {
        return Err("invalid_patch".into());
    }
    let input: Value = serde_json::from_str(text).map_err(|_| "invalid_patch")?;
    let rows = input.as_array().ok_or("invalid_patch")?;
    if rows.len() > 1024 {
        return Err("invalid_patch".into());
    }
    rows.iter()
        .map(|row| {
            let object = row.as_object().ok_or("invalid_patch")?;
            let op = object
                .get("op")
                .and_then(Value::as_str)
                .ok_or("invalid_patch")?;
            let path = object
                .get("path")
                .and_then(Value::as_str)
                .ok_or("invalid_patch")?
                .to_owned();
            let value = || {
                object
                    .get("value")
                    .cloned()
                    .ok_or_else(|| async_graphql::Error::new("invalid_patch"))
            };
            match op {
                "add" if object.len() == 3 => Ok(Operation::Add {
                    path,
                    value: value()?,
                }),
                "remove" if object.len() == 2 => Ok(Operation::Remove { path }),
                "replace" if object.len() == 3 => Ok(Operation::Replace {
                    path,
                    value: value()?,
                }),
                "test" if object.len() == 3 => Ok(Operation::Test {
                    path,
                    value: value()?,
                }),
                _ => Err("invalid_patch".into()),
            }
        })
        .collect()
}

impl DefinitionMutation {
    fn mutate(
        &self,
        ctx: &Context<'_>,
        workflow_name: &str,
        expected_version: &str,
        revision: i32,
        reason: Option<&str>,
        action: DefinitionAction<'_>,
    ) -> async_graphql::Result<DefinitionNavigationPayload> {
        let (principal, key) = self.0.key(ctx, workflow_name, Scope::Operate)?;
        let expected = version_id(expected_version)?;
        let reason = reason.unwrap_or("definition mutation");
        if reason.trim().is_empty() || reason.len() > 1024 {
            return Err("definition_conflict_or_invalid".into());
        }
        let result_revision = Arc::new(OnceLock::new());
        if !matches!(&action, DefinitionAction::Edit(_)) {
            revision.checked_add(1).ok_or("revision_out_of_range")?;
            let adapter = sqlite::SqliteDefinitionStore {
                store: Arc::clone(&self.0.store),
                name: key.clone(),
                actor: principal.id.clone(),
                expected_revision: Some(i64::from(revision)),
                history_retention: None,
                result_revision: Some(Arc::clone(&result_revision)),
            };
            let snapshot = adapter
                .load()
                .map_err(|_| async_graphql::Error::new("definition_unavailable"))?;
            if snapshot.current.id != expected_version {
                return Err("definition_conflict_or_invalid".into());
            }
            let selected = match &action {
                DefinitionAction::Restore(target) => adapter
                    .find_revision(&target.to_string())
                    .map_err(|_| async_graphql::Error::new("definition_unavailable"))?,
                DefinitionAction::Undo => snapshot
                    .cursor
                    .checked_sub(1)
                    .and_then(|i| snapshot.history.get(i).cloned()),
                DefinitionAction::Redo => snapshot
                    .cursor
                    .checked_add(1)
                    .and_then(|i| snapshot.history.get(i).cloned()),
                DefinitionAction::Edit(_) => None,
            }
            .ok_or("definition_conflict_or_invalid")?;
            if !self.0.authority.validate(&key, &selected.document) {
                return Err("definition_conflict_or_invalid".into());
            }
            let projected = self
                .0
                .authority
                .project(&principal, &selected.document)
                .ok_or("projection_failed")?;
            let service = DefinitionService::new(adapter);
            let result = match action {
                DefinitionAction::Restore(target) => {
                    service.restore(expected_version, reason, &target.to_string())
                }
                DefinitionAction::Undo => service.undo(expected_version, reason),
                DefinitionAction::Redo => service.redo(expected_version, reason),
                DefinitionAction::Edit(_) => unreachable!(),
            }
            .map_err(|_| async_graphql::Error::new("definition_conflict_or_invalid"))?;
            return Ok(DefinitionNavigationPayload {
                version: DefinitionVersion {
                    version_id: result.current.id,
                    revision: *result_revision.get().ok_or("definition_unavailable")?,
                    document_json: sorted_json(&projected).map_err(internal)?,
                },
            });
        }
        let adapter = sqlite::SqliteDefinitionStore {
            store: Arc::clone(&self.0.store),
            name: key.clone(),
            actor: principal.id.clone(),
            expected_revision: Some(i64::from(revision)),
            history_retention: None,
            result_revision: Some(Arc::clone(&result_revision)),
        };
        let snapshot = adapter
            .load()
            .map_err(|_| async_graphql::Error::new("definition_unavailable"))?;
        if snapshot.current.document.get("formatVersion").is_some() {
            revision.checked_add(1).ok_or("revision_out_of_range")?;
            let authority = Arc::clone(&self.0.authority);
            let resolve_key = key.clone();
            let resolve_principal = principal.clone();
            let service = DefinitionService::new(adapter).with_authored_resolver(move |overlay| {
                let bundle = authority
                    .overlay(&resolve_key, overlay)
                    .ok_or(EditError::InvalidInput)?;
                let document =
                    Document::from_bundle(&bundle).map_err(|_| EditError::InvalidInput)?;
                let value = serde_json::to_value(document).map_err(|_| EditError::InvalidInput)?;
                if !authority.validate(&resolve_key, &value)
                    || authority.project(&resolve_principal, &value).is_none()
                {
                    return Err(EditError::InvalidInput);
                }
                Ok(bundle)
            });
            let edited = match action {
                DefinitionAction::Edit(DefinitionEdit::Patch(text)) => {
                    service.update(expected_version, reason, &patch_operations(text)?)
                }
                DefinitionAction::Edit(DefinitionEdit::Prompt {
                    node_id,
                    field,
                    text,
                }) if field == "prompt" && text.len() <= 1024 * 1024 => {
                    service.update_node_prompt(expected_version, reason, node_id, text)
                }
                _ => return Err("definition_conflict_or_invalid".into()),
            }
            .map_err(|_| async_graphql::Error::new("definition_conflict_or_invalid"))?;
            let value = self
                .0
                .authority
                .project(&principal, &edited.current.document)
                .ok_or("projection_failed")?;
            return Ok(DefinitionNavigationPayload {
                version: DefinitionVersion {
                    version_id: edited.current.id,
                    revision: *result_revision.get().ok_or("definition_unavailable")?,
                    document_json: sorted_json(&value).map_err(internal)?,
                },
            });
        }
        let result = self
            .0
            .store
            .immediate_transaction(|tx| {
                history::require_revision(tx, &key, i64::from(revision))?;
                if revision == i32::MAX {
                    return Ok(None);
                }
                let id = match action {
                    DefinitionAction::Restore(target) => {
                        history::restore_if_head(tx, &key, expected, target)?
                    }
                    DefinitionAction::Undo => match history::undo_if_head(tx, &key, expected)? {
                        Some(id) => id,
                        None => return Ok(None),
                    },
                    DefinitionAction::Redo => match history::redo_if_head(tx, &key, expected)? {
                        Some(id) => id,
                        None => return Ok(None),
                    },
                    DefinitionAction::Edit(edit) => {
                        if history::head(tx, &key)? != Some(expected) {
                            return Ok(None);
                        }
                        let before = history::reconstruct_for(tx, &key, expected)?;
                        let Some(after) = self.0.authority.edit(&key, &before, edit) else {
                            return Ok(None);
                        };
                        if !self.0.authority.validate(&key, &after)
                            || self.0.authority.project(&principal, &after).is_none()
                        {
                            return Ok(None);
                        }
                        history::commit_if_head(tx, &key, Some(expected), &after)?
                    }
                };
                let value = history::reconstruct_for(tx, &key, id)?;
                let projected = self.0.authority.project(&principal, &value);
                if !self.0.authority.validate(&key, &value) || projected.is_none() {
                    // Return an error so the immediate transaction rolls back.
                    history::require_revision(tx, &key, -1)?;
                }
                Ok(Some((id, history::revision(tx, &key)?, projected)))
            })
            .map_err(internal)?;
        let (id, revision, projected) = result.ok_or("definition_conflict_or_invalid")?;
        let projected = projected.ok_or("projection_failed")?;
        Ok(DefinitionNavigationPayload {
            version: DefinitionVersion {
                version_id: id.to_string(),
                revision: i32::try_from(revision).map_err(|_| "revision_out_of_range")?,
                document_json: sorted_json(&projected).map_err(internal)?,
            },
        })
    }
}
enum DefinitionAction<'a> {
    Restore(i64),
    Undo,
    Redo,
    Edit(DefinitionEdit<'a>),
}

#[Object]
impl DefinitionMutation {
    async fn import_workflow_definition(
        &self,
        ctx: &Context<'_>,
        input: DefinitionImportInput,
    ) -> async_graphql::Result<DefinitionImportPayload> {
        let (principal, key) = self.0.key(ctx, &input.workflow_name, Scope::Operate)?;
        let bundle = self
            .0
            .authority
            .source(&principal, &key)
            .ok_or("definition_unavailable")?;
        let document = Document::from_bundle(&bundle).map_err(internal)?;
        let source = serde_json::to_value(&document).map_err(internal)?;
        if !self.0.authority.validate(&key, &source) {
            return Err("definition_unavailable".into());
        }
        let projected_source = self
            .0
            .authority
            .project(&principal, &source)
            .ok_or("projection_failed")?;
        let retention = input
            .history_retention
            .map(|value| {
                if (0..=10_000).contains(&value) {
                    Ok(value as usize)
                } else {
                    Err("invalid_retention")
                }
            })
            .transpose()?;
        let adapter = sqlite::SqliteDefinitionStore {
            store: Arc::clone(&self.0.store),
            name: key.clone(),
            actor: principal.id.clone(),
            expected_revision: input.expected_revision.map(i64::from),
            history_retention: retention,
            result_revision: None,
        };
        let service = DefinitionService::new(adapter);
        let mode = if input.force.unwrap_or(false) {
            if input.expected_revision.is_none() {
                return Err("definition_conflict_or_invalid".into());
            }
            ImportMode::Force {
                expected_version_id: input
                    .expected_version_id
                    .as_deref()
                    .ok_or("definition_conflict_or_invalid")?,
                reason: input
                    .reason
                    .as_deref()
                    .ok_or("definition_conflict_or_invalid")?,
            }
        } else {
            ImportMode::Check
        };
        let result = service
            .import_definition(&document, mode, &principal.id)
            .map_err(|_| async_graphql::Error::new("definition_unavailable"))?;
        let current = &result.state.snapshot.current;
        let projected_current = self
            .0
            .authority
            .project(&principal, &current.document)
            .ok_or("projection_failed")?;
        let mut diff = Vec::new();
        if result.outcome == ImportOutcome::Differs {
            diff_values(
                "",
                Some(&projected_current),
                Some(&projected_source),
                &mut diff,
            )?;
        }
        let version = self.0.output(
            &principal,
            version_id(&current.id)?,
            i64::try_from(result.state.generation).map_err(internal)?,
            &current.document,
        )?;
        let outcome = match result.outcome {
            ImportOutcome::Seeded => "seeded",
            ImportOutcome::Unchanged => "unchanged",
            ImportOutcome::Differs => "differs",
            ImportOutcome::ForceUpdated => "forceUpdated",
        };
        Ok(DefinitionImportPayload {
            outcome: outcome.into(),
            version,
            diff,
        })
    }
    async fn export_workflow_definition(
        &self,
        ctx: &Context<'_>,
        input: DefinitionExportInput,
    ) -> async_graphql::Result<DefinitionExportPayload> {
        let (principal, key) = self.0.key(ctx, &input.workflow_name, Scope::Operate)?;
        let adapter = sqlite::SqliteDefinitionStore {
            store: Arc::clone(&self.0.store),
            name: key.clone(),
            actor: principal.id.clone(),
            expected_revision: None,
            history_retention: None,
            result_revision: None,
        };
        let service = DefinitionService::new(adapter);
        let selected = match input.version_id {
            Some(id) => id,
            None => self
                .0
                .store
                .transaction(|tx| history::head(tx, &key))
                .map_err(internal)?
                .ok_or("definition_unavailable")?
                .to_string(),
        };
        let document = service
            .show(Some(&selected))
            .map_err(|_| async_graphql::Error::new("definition_unavailable"))?;
        let value = serde_json::to_value(document).map_err(internal)?;
        let projected = self
            .0
            .authority
            .project(&principal, &value)
            .ok_or("projection_failed")?;
        let authored = projected
            .get("authoredFiles")
            .and_then(Value::as_object)
            .ok_or("projection_failed")?;
        let files = authored
            .iter()
            .map(|(path, value)| {
                Ok(DefinitionExportFile {
                    path: path.clone(),
                    content: value.as_str().ok_or("projection_failed")?.to_owned(),
                })
            })
            .collect::<async_graphql::Result<Vec<_>>>()?;
        let wrote_to_source = input.write_to_source.unwrap_or(false);
        let target = if wrote_to_source {
            let (source, transaction) = self
                .0
                .authority
                .export_source(&principal, &key)
                .ok_or("definition_unavailable")?;
            ExportTarget::ExistingSource {
                source,
                overwrite: true,
                transaction,
            }
        } else {
            ExportTarget::Files
        };
        service.export(Some(&selected), target).map_err(internal)?;
        Ok(DefinitionExportPayload {
            files,
            wrote_to_source,
        })
    }
    async fn restore_workflow_definition(
        &self,
        ctx: &Context<'_>,
        input: DefinitionNavigationInput,
    ) -> async_graphql::Result<DefinitionNavigationPayload> {
        let target = version_id(input.version_id.as_deref().ok_or("invalid_version")?)?;
        self.mutate(
            ctx,
            &input.workflow_name,
            &input.expected_version_id,
            input.expected_revision,
            input.reason.as_deref(),
            DefinitionAction::Restore(target),
        )
    }
    async fn undo_workflow_definition(
        &self,
        ctx: &Context<'_>,
        input: DefinitionNavigationInput,
    ) -> async_graphql::Result<DefinitionNavigationPayload> {
        self.mutate(
            ctx,
            &input.workflow_name,
            &input.expected_version_id,
            input.expected_revision,
            input.reason.as_deref(),
            DefinitionAction::Undo,
        )
    }
    async fn redo_workflow_definition(
        &self,
        ctx: &Context<'_>,
        input: DefinitionNavigationInput,
    ) -> async_graphql::Result<DefinitionNavigationPayload> {
        self.mutate(
            ctx,
            &input.workflow_name,
            &input.expected_version_id,
            input.expected_revision,
            input.reason.as_deref(),
            DefinitionAction::Redo,
        )
    }
    async fn update_workflow_definition(
        &self,
        ctx: &Context<'_>,
        input: DefinitionUpdateInput,
    ) -> async_graphql::Result<DefinitionNavigationPayload> {
        let patch = input.patch_json.as_deref().ok_or("invalid_patch")?;
        self.mutate(
            ctx,
            &input.workflow_name,
            &input.expected_version_id,
            input.expected_revision,
            input.reason.as_deref(),
            DefinitionAction::Edit(DefinitionEdit::Patch(patch)),
        )
    }
    async fn update_workflow_definition_prompt(
        &self,
        ctx: &Context<'_>,
        input: DefinitionUpdateInput,
    ) -> async_graphql::Result<DefinitionNavigationPayload> {
        let edit = DefinitionEdit::Prompt {
            node_id: input.node_id.as_deref().ok_or("invalid_prompt")?,
            field: input.field.as_deref().ok_or("invalid_prompt")?,
            text: input.text.as_deref().ok_or("invalid_prompt")?,
        };
        self.mutate(
            ctx,
            &input.workflow_name,
            &input.expected_version_id,
            input.expected_revision,
            input.reason.as_deref(),
            DefinitionAction::Edit(edit),
        )
    }
}

#[cfg(test)]
mod tests;

#[cfg(all(test, unix))]
mod source_tests;

#[cfg(test)]
mod sorted_json_tests {
    #[test]
    fn nested_objects_use_feature_off_bytes() {
        let value: serde_json::Value =
            serde_json::from_str(r#"{"z":3,"a":{"z":1,"b":2}}"#).unwrap();
        assert_eq!(
            super::sorted_json(&value).unwrap(),
            r#"{"a":{"b":2,"z":1},"z":3}"#
        );
    }
}
