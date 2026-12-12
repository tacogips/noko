//! Composition adapters for drone orchestration.
use crate::composition::{
    Composition,
    execution::resolve::{caller_visibility_for, resolve_db_workflow},
    session_store::LocalSessionStore,
};
use noko_orchestrator::launcher::{CatalogEntry, WorkflowCatalogPort};
use noko_registry::{
    catalog::{Catalog, CatalogScope, DirectSource, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_store_sqlite::workflows::{WorkflowListFilter, list_visible_workflows};
use std::{collections::BTreeSet, fmt::Write, path::PathBuf, sync::Mutex};

fn sorted_json_bytes(value: &serde_json::Value) -> Result<Vec<u8>, serde_json::Error> {
    let mut sorted = value.clone();
    sorted.sort_all_objects();
    serde_json::to_vec(&sorted)
}

enum CatalogBackend {
    Db(Box<Composition>),
    Filesystem(Box<Catalog>),
}

/// Workflow discovery using the same catalog roots and selection rules as local runs.
pub struct CompositionWorkflowCatalog {
    backend: CatalogBackend,
    diagnostics: Mutex<Vec<String>>,
}

impl CompositionWorkflowCatalog {
    /// Discover workflows strictly from the configured SQLite database (D39).
    #[must_use]
    pub fn from_composition(ctx: &Composition) -> Self {
        Self {
            backend: CatalogBackend::Db(Box::new(ctx.clone())),
            diagnostics: Mutex::new(Vec::new()),
        }
    }

    #[must_use]
    pub fn new(project: PathBuf, app_root: PathBuf) -> Self {
        let home = app_root.join("workflows");
        let registry = MutableRegistry::new(home.join("temporary-workflows"), app_root.join("tmp"));
        let catalog = Catalog::new(project.clone(), home, registry);
        Self {
            backend: CatalogBackend::Filesystem(Box::new(super::parents::with_installed_parents(
                catalog, &app_root, &project,
            ))),
            diagnostics: Mutex::new(Vec::new()),
        }
    }

    /// Add explicitly selected definition directories, as supported by local runs.
    pub fn with_definition_dirs(mut self, directories: Vec<PathBuf>) -> Result<Self, String> {
        let sources = directories
            .into_iter()
            .map(|directory| {
                let directory = directory
                    .canonicalize()
                    .map_err(|error| error.to_string())?;
                if !directory.join("workflow.json").is_file() {
                    return Err("workflow definition directory has no workflow.json".to_owned());
                }
                let name = directory
                    .file_name()
                    .and_then(|name| name.to_str())
                    .ok_or_else(|| "workflow definition directory has an invalid name".to_owned())?
                    .to_owned();
                Ok(DirectSource {
                    scope: CatalogScope::Project,
                    name,
                    directory,
                })
            })
            .collect::<Result<Vec<_>, String>>()?;
        if let CatalogBackend::Filesystem(catalog) = self.backend {
            self.backend =
                CatalogBackend::Filesystem(Box::new(catalog.with_direct_sources(sources)));
        }
        Ok(self)
    }

    /// Drain diagnostics collected while listing or loading workflows.
    pub fn take_diagnostics(&self) -> Vec<String> {
        let mut diagnostics = self
            .diagnostics
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        std::mem::take(&mut *diagnostics)
    }

    fn diagnostic(&self, message: String) {
        self.diagnostics
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(message);
    }

    fn digest_value(definition: &serde_json::Value) -> Option<String> {
        let bytes = sorted_json_bytes(definition).ok()?;
        let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
        let mut hash = String::with_capacity(64);
        for byte in digest.as_ref() {
            write!(&mut hash, "{byte:02x}").ok()?;
        }
        Some(hash)
    }

    fn load_name(&self, name: &str) -> Option<(serde_json::Value, String)> {
        match &self.backend {
            CatalogBackend::Db(ctx) => {
                let store = match LocalSessionStore::open(ctx) {
                    Ok(store) => store,
                    Err(error) => {
                        self.diagnostic(format!("workflow catalog unavailable: {error}"));
                        return None;
                    }
                };
                let snapshot = resolve_db_workflow(ctx, &store, name, None, false).ok()?;
                let has_detached_payloads =
                    serde_json::from_str::<serde_json::Value>(&snapshot.record.payloads_json)
                        .ok()
                        .and_then(|value| value.as_object().map(|map| !map.is_empty()))
                        .unwrap_or(false);
                if has_detached_payloads {
                    self.diagnostic(format!(
                        "omitting workflow {name}: detached node payloads cannot be represented by the catalog port"
                    ));
                    return None;
                }
                let definition: serde_json::Value =
                    serde_json::from_str(&snapshot.record.definition_json).ok()?;
                let hash = Self::digest_value(&definition)?;
                Some((definition, hash))
            }
            CatalogBackend::Filesystem(catalog) => {
                let (_, bundle) = catalog
                    .load_resolved(&WorkflowQuery {
                        scope: WorkflowScope::Auto,
                        name: name.to_owned(),
                        origin_id: None,
                        include_deactivated: false,
                    })
                    .ok()?;
                // The port cannot carry detached node payloads; do not silently discard them.
                if !bundle.node_payloads.is_empty() {
                    self.diagnostic(format!(
                        "omitting workflow {name}: detached node payloads cannot be represented by the catalog port"
                    ));
                    return None;
                }
                let definition = serde_json::to_value(bundle.workflow).ok()?;
                let hash = Self::digest_value(&definition)?;
                Some((definition, hash))
            }
        }
    }
}

impl WorkflowCatalogPort for CompositionWorkflowCatalog {
    fn list(&self) -> Vec<CatalogEntry> {
        let names: BTreeSet<String> = match &self.backend {
            CatalogBackend::Db(ctx) => {
                let store = match LocalSessionStore::open(ctx) {
                    Ok(store) => store,
                    Err(error) => {
                        self.diagnostic(format!("workflow catalog unavailable: {error}"));
                        return Vec::new();
                    }
                };
                let visibility = caller_visibility_for(&ctx.cwd, None);
                let records = match list_visible_workflows(
                    &store.store,
                    &WorkflowListFilter {
                        visibility,
                        source_kind: None,
                        package_name: None,
                        active: Some(true),
                        query: None,
                    },
                ) {
                    Ok(records) => records,
                    Err(error) => {
                        self.diagnostic(format!("workflow catalog unavailable: {error}"));
                        return Vec::new();
                    }
                };
                records.into_iter().map(|record| record.id).collect()
            }
            CatalogBackend::Filesystem(catalog) => {
                let entries = match catalog.list() {
                    Ok(entries) => entries,
                    Err(error) => {
                        self.diagnostic(format!("workflow catalog unavailable: {error}"));
                        return Vec::new();
                    }
                };
                entries
                    .into_iter()
                    .map(|entry| entry.candidate.workflow_name)
                    .collect()
            }
        };
        names
            .into_iter()
            .filter_map(|name| {
                let (definition, content_sha256) = self.load_name(&name)?;
                let tags = definition
                    .get("tags")
                    .and_then(serde_json::Value::as_array)
                    .map(|tags| {
                        tags.iter()
                            .filter_map(serde_json::Value::as_str)
                            .map(str::to_owned)
                            .collect()
                    })
                    .unwrap_or_default();
                let description = definition
                    .get("description")
                    .and_then(serde_json::Value::as_str)
                    .unwrap_or_default()
                    .to_owned();
                Some(CatalogEntry {
                    workflow_id: name,
                    content_sha256,
                    tags,
                    description,
                })
            })
            .collect()
    }

    fn load(&self, id: &str) -> Option<(serde_json::Value, String)> {
        self.load_name(id)
    }
}

/// Materialize bound inline agents as node files so the runner can apply patches.
fn materialize_bound_agents(
    directory: &std::path::Path,
    definition: &serde_json::Value,
    payloads: &noko_workflow::validate::NodePayloads,
    runtime_variables: Option<&serde_json::Value>,
) -> Result<serde_json::Value, String> {
    let mut definition = definition.clone();
    let Some(nodes) = definition
        .get_mut("nodes")
        .and_then(serde_json::Value::as_array_mut)
    else {
        return if payloads.is_empty() {
            Ok(definition)
        } else {
            Err("bound workflow has no nodes".into())
        };
    };
    for (index, node) in nodes.iter_mut().enumerate() {
        let Some(id) = node.get("id").and_then(serde_json::Value::as_str) else {
            continue;
        };
        if !payloads.keys().any(|bound| bound.as_str() == id) {
            continue;
        }
        let id = id.to_owned();
        let mut agent = node.as_object().cloned().ok_or("invalid bound agent")?;
        if agent
            .remove("kind")
            .and_then(|v| v.as_str().map(str::to_owned))
            .as_deref()
            != Some("agent")
        {
            return Err("bound node is not an inline agent".into());
        }
        agent.remove("id");
        if let Some(bound) = payloads
            .iter()
            .find_map(|(key, value)| (key.as_str() == id).then_some(value))
        {
            for key in [
                "executionBackend",
                "model",
                "effort",
                "agentSandbox",
                "sandbox",
            ] {
                if let Some(value) = bound.get(key) {
                    agent.insert(key.to_owned(), value.clone());
                }
            }
        }
        if let Some(variables) = runtime_variables.and_then(serde_json::Value::as_object) {
            let existing = agent
                .entry("variables")
                .or_insert_with(|| serde_json::json!({}));
            let existing = existing.as_object_mut().ok_or("invalid agent variables")?;
            for (key, value) in variables {
                if value.is_string() || value.is_number() || value.is_boolean() || value.is_null() {
                    existing.insert(format!("variables.{key}"), value.clone());
                }
            }
        }
        agent.insert("nodeType".into(), serde_json::json!("agent"));
        let filename = format!("bound-agent-{index}.json");
        let file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(directory.join(&filename))
            .map_err(|e| e.to_string())?;
        let mut agent = serde_json::Value::Object(agent);
        agent.sort_all_objects();
        serde_json::to_writer(file, &agent).map_err(|e| e.to_string())?;
        *node = serde_json::json!({"id": id, "nodeFile": filename});
    }
    Ok(definition)
}

mod launch;
mod tool_grant;
pub use launch::LocalDroneLauncher;
pub mod readonly;
pub mod readonly_host;
mod turn;
pub mod worker;
pub use turn::{CompositionTurnRunner, parse_turn_output};

#[cfg(test)]
mod sorted_json_bytes_tests {
    #[test]
    fn materialized_agent_bytes_sort_nested_objects() {
        let temp = tempfile::tempdir().unwrap();
        let definition: serde_json::Value =
            serde_json::from_str(r#"{"nodes":[{"id":"n","kind":"agent","config":{"z":1,"a":2}}]}"#)
                .unwrap();
        let payloads = noko_workflow::validate::NodePayloads::from([(
            noko_workflow::model::NodeId::new("n").unwrap(),
            serde_json::json!({}),
        )]);
        super::materialize_bound_agents(temp.path(), &definition, &payloads, None).unwrap();
        assert_eq!(
            std::fs::read(temp.path().join("bound-agent-0.json")).unwrap(),
            br#"{"config":{"a":2,"z":1},"nodeType":"agent"}"#
        );
    }

    #[test]
    fn sorted_json_bytes_sort_nested_objects() {
        let value: serde_json::Value =
            serde_json::from_str(r#"{"z":{"b":1,"a":2},"a":0}"#).unwrap();
        assert_eq!(
            super::sorted_json_bytes(&value).unwrap(),
            br#"{"a":0,"z":{"a":2,"b":1}}"#
        );
    }
}
