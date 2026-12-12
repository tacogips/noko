//! Isolated workflow definition operations backed by transactional history.
pub mod host;
mod mutate;
mod ops;
pub mod sqlite;
use mutate::OwnedDefinitionAction;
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

pub(super) fn sorted_json(value: &Value) -> serde_json::Result<String> {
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
fn definition_unavailable() -> async_graphql::Error {
    "definition_unavailable".into()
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
        let provider = Arc::clone(&self.0);
        crate::offload::offload(definition_unavailable, move || {
            provider.history_blocking(principal, key, workflow_name, limit)
        })
        .await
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
        let provider = Arc::clone(&self.0);
        crate::offload::offload(definition_unavailable, move || {
            provider.definition_blocking(principal, key, wanted)
        })
        .await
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
        let provider = Arc::clone(&self.0);
        crate::offload::offload(definition_unavailable, move || {
            provider.diff_blocking(principal, key, from, to, against_file)
        })
        .await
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

impl DefinitionMutation {
    async fn mutate(
        &self,
        ctx: &Context<'_>,
        workflow_name: &str,
        expected_version: &str,
        revision: i32,
        reason: Option<&str>,
        action: OwnedDefinitionAction,
    ) -> async_graphql::Result<DefinitionNavigationPayload> {
        let (principal, key) = self.0.key(ctx, workflow_name, Scope::Operate)?;
        let expected = version_id(expected_version)?;
        let reason = reason.unwrap_or("definition mutation");
        if reason.trim().is_empty() || reason.len() > 1024 {
            return Err("definition_conflict_or_invalid".into());
        }
        let reason = reason.to_owned();
        let expected_version = expected_version.to_owned();
        let provider = Arc::clone(&self.0);
        crate::offload::offload(definition_unavailable, move || {
            provider.mutate_blocking(
                principal,
                key,
                expected,
                expected_version,
                revision,
                reason,
                action,
            )
        })
        .await
    }
}
#[Object]
impl DefinitionMutation {
    async fn import_workflow_definition(
        &self,
        ctx: &Context<'_>,
        input: DefinitionImportInput,
    ) -> async_graphql::Result<DefinitionImportPayload> {
        let (principal, key) = self.0.key(ctx, &input.workflow_name, Scope::Operate)?;
        let provider = Arc::clone(&self.0);
        crate::offload::offload(definition_unavailable, move || {
            provider.import_blocking(principal, key, input)
        })
        .await
    }
    async fn export_workflow_definition(
        &self,
        ctx: &Context<'_>,
        input: DefinitionExportInput,
    ) -> async_graphql::Result<DefinitionExportPayload> {
        let (principal, key) = self.0.key(ctx, &input.workflow_name, Scope::Operate)?;
        let provider = Arc::clone(&self.0);
        crate::offload::offload(definition_unavailable, move || {
            provider.export_blocking(principal, key, input)
        })
        .await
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
            OwnedDefinitionAction::Restore(target),
        )
        .await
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
            OwnedDefinitionAction::Undo,
        )
        .await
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
            OwnedDefinitionAction::Redo,
        )
        .await
    }
    async fn update_workflow_definition(
        &self,
        ctx: &Context<'_>,
        input: DefinitionUpdateInput,
    ) -> async_graphql::Result<DefinitionNavigationPayload> {
        let patch = input.patch_json.ok_or("invalid_patch")?;
        self.mutate(
            ctx,
            &input.workflow_name,
            &input.expected_version_id,
            input.expected_revision,
            input.reason.as_deref(),
            OwnedDefinitionAction::Patch(patch),
        )
        .await
    }
    async fn update_workflow_definition_prompt(
        &self,
        ctx: &Context<'_>,
        input: DefinitionUpdateInput,
    ) -> async_graphql::Result<DefinitionNavigationPayload> {
        let edit = OwnedDefinitionAction::Prompt {
            node_id: input.node_id.ok_or("invalid_prompt")?,
            field: input.field.ok_or("invalid_prompt")?,
            text: input.text.ok_or("invalid_prompt")?,
        };
        self.mutate(
            ctx,
            &input.workflow_name,
            &input.expected_version_id,
            input.expected_revision,
            input.reason.as_deref(),
            edit,
        )
        .await
    }
}

#[cfg(test)]
mod tests;

#[cfg(all(test, unix))]
mod source_tests;
