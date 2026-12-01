//! Host-only workflow improvement against an immutable admitted definition.
use super::WorkflowOpsGrant;
use noko_plugin::invocation::ScopeSet;
use noko_registry::{
    catalog::{WorkflowQuery, WorkflowScope},
    definition::{
        document::Document,
        patch::{self, Operation},
    },
    mutable::MutableError,
    service::RegistryService,
};
use noko_session::AdapterError;
use noko_workflow::{
    model::{NodeKind, WorkflowDefinition, WorkflowId},
    validate::{DefaultValidator, ValidationContext, validate_authored_bytes},
};
use serde_json::{Value, json};
use std::{collections::BTreeSet, fmt::Write};

const ID: &str = "noko/improve-workflow-apply";
const MAX_PATCH_BYTES: usize = 128 * 1024;
const MAX_OPERATIONS: usize = 128;

/// All fields except upstream payloads are provided by the admitting host.
pub(super) struct ApplyInvocation<'a> {
    pub grant: &'a WorkflowOpsGrant,
    pub ceiling: &'a ScopeSet,
    pub owner: &'a str,
    pub workflow: &'a WorkflowId,
    pub origin: &'a str,
    /// Trusted host contract: captured from the sealed admission root after verifying
    /// origin, registry tree digest and definition revision. Never accept upstream data here.
    pub pinned: &'a Document,
    pub context_step: &'a str,
    pub context_node: &'a str,
    pub context: &'a Value,
    pub proposal: &'a Value,
    pub extra_excluded: &'a BTreeSet<String>,
    pub validation: &'a ValidationContext<'a>,
}
fn error() -> AdapterError {
    AdapterError("workflow apply source invalid".into())
}
fn revision(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(64);
    for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
        let _ = write!(out, "{byte:02x}");
    }
    out
}
fn result(status: &str, reason: Option<&str>, rev: Option<&str>) -> Value {
    json!({"status":status,"reason":reason,"revision":rev,"digest":rev,"when":{"applied":status == "applied"}})
}
fn operations(value: &Value) -> Option<Vec<Operation>> {
    let array = value.as_array()?;
    if array.len() > MAX_OPERATIONS || serde_json::to_vec(value).ok()?.len() > MAX_PATCH_BYTES {
        return None;
    }
    array
        .iter()
        .map(|v| {
            let obj = v.as_object()?;
            let path = obj.get("path")?.as_str()?.to_owned();
            // Only workflow.json may change. Never allow replacing the view root.
            if path != "/workflow.json" && !path.starts_with("/workflow.json/") {
                return None;
            }
            let val = || obj.get("value").cloned();
            match obj.get("op")?.as_str()? {
                "add" if obj.len() == 3 => Some(Operation::Add {
                    path,
                    value: val()?,
                }),
                "remove" if obj.len() == 2 => Some(Operation::Remove { path }),
                "replace" if obj.len() == 3 => Some(Operation::Replace {
                    path,
                    value: val()?,
                }),
                "test" if obj.len() == 3 => Some(Operation::Test {
                    path,
                    value: val()?,
                }),
                _ => None,
            }
        })
        .collect()
}
fn plugin_id(node: &noko_workflow::model::NodeRef) -> Option<&str> {
    match &node.kind {
        NodeKind::Plugin(p) => Some(p.plugin_id.as_str()),
        NodeKind::Registry(r) => r.plugin.as_ref().map(|p| p.plugin_id.as_str()),
        _ => None,
    }
}
fn protected(document: &Document, extra: &BTreeSet<String>) -> BTreeSet<String> {
    let mut out = extra.clone();
    for node in document
        .runtime
        .workflow
        .nodes
        .iter()
        .chain(&document.runtime.workflow.node_registry)
    {
        if matches!(
            plugin_id(node),
            Some("noko/improve-workflow-context" | "noko/improve-workflow-apply")
        ) {
            out.insert(node.id.to_string());
        }
    }
    for (id, payload) in &document.runtime.node_payloads {
        if [Some(payload), payload.get("plugin"), payload.get("addon")]
            .into_iter()
            .flatten()
            .any(|v| {
                ["pluginId", "addonId", "name"].into_iter().any(|k| {
                    v.get(k)
                        .and_then(Value::as_str)
                        .and_then(|s| noko_workflow::model::PluginId::new(s).ok())
                        .is_some_and(|p| {
                            matches!(
                                p.as_str(),
                                "noko/improve-workflow-context" | "noko/improve-workflow-apply"
                            )
                        })
                })
            })
        {
            out.insert(id.to_string());
        }
    }
    out
}
fn footprint(workflow: &Value, ids: &BTreeSet<String>) -> Value {
    let mut rows = Vec::new();
    for field in ["nodes", "nodeRegistry", "steps"] {
        if let Some(items) = workflow.get(field).and_then(Value::as_array) {
            for row in items {
                if row
                    .get("id")
                    .and_then(Value::as_str)
                    .is_some_and(|id| ids.contains(id))
                    || row
                        .get("nodeId")
                        .and_then(Value::as_str)
                        .is_some_and(|id| ids.contains(id))
                {
                    rows.push(json!([field, row]));
                }
            }
        }
    }
    json!(rows)
}
/// Does not enable dispatch; the caller must supply an admission-backed pinned document.
pub(super) fn execute(
    service: &RegistryService,
    active: &impl Fn(&str) -> bool,
    call: ApplyInvocation<'_>,
) -> Result<Value, AdapterError> {
    match execute_with_writer(active, call, &|pin, query, raw, replacement| {
        service
            .update_definition_for_origin(query, &pin.definition_revision, active, &|current| {
                if current == raw {
                    Ok(replacement.to_vec())
                } else {
                    Err(MutableError::RegistryConflict)
                }
            })
            .map_err(|e| match e {
                noko_registry::catalog::CatalogError::Mutable(MutableError::RegistryConflict) => {
                    AdapterError("definition_conflict".into())
                }
                _ => error(),
            })
    }) {
        Err(e) if e.0 == "definition_conflict" => {
            Ok(result("rejected", Some("definition_conflict"), None))
        }
        other => other,
    }
}

/// Validate the proposal before delegating publication to a trusted host.
pub(super) fn execute_with_writer(
    active: &impl Fn(&str) -> bool,
    call: ApplyInvocation<'_>,
    writer: &impl Fn(
        &super::PinnedWorkflow,
        &WorkflowQuery,
        &[u8],
        &[u8],
    ) -> Result<String, AdapterError>,
) -> Result<Value, AdapterError> {
    let pin = call
        .grant
        .pinned
        .as_ref()
        .ok_or_else(|| AdapterError("workflow operation unauthorized".into()))?;
    if call.owner != call.grant.owner
        || call.workflow != &call.grant.workflow_id
        || call.origin != pin.origin_id
        || !call.grant.allowed.contains(ID)
        || !call.ceiling.contains(ID)
    {
        return Err(AdapterError("workflow operation unauthorized".into()));
    }
    if !active(call.workflow.as_str()) {
        return Err(error());
    }
    let document = call.pinned;
    let raw = document
        .authored_files
        .get("workflow.json")
        .ok_or_else(error)?;
    if revision(raw.as_bytes()) != pin.definition_revision
        || document.runtime.workflow.id != *call.workflow
    {
        return Err(error());
    }
    Document::decode(&document.canonical_bytes().map_err(|_| error())?).map_err(|_| error())?;
    let authored = validate_authored_bytes(raw.as_bytes()).map_err(|_| error())?;
    let original_graph = WorkflowDefinition::materialize(authored).map_err(|_| error())?;
    let node_matches = document
        .runtime
        .workflow
        .nodes
        .iter()
        .chain(&document.runtime.workflow.node_registry)
        .any(|n| {
            n.id.as_str() == call.context_node
                && plugin_id(n) == Some("noko/improve-workflow-context")
        });
    if !node_matches
        || !original_graph
            .steps()
            .iter()
            .any(|s| s.id.as_str() == call.context_step && s.node_id.as_str() == call.context_node)
    {
        return Err(error());
    }
    if call.context.get("status").and_then(Value::as_str) != Some("ok") {
        return Ok(result("skipped", Some("contextUnavailable"), None));
    }
    let mut view = document.authored_view().map_err(|_| error())?;
    if call.context.get("baseRevision").and_then(Value::as_str)
        != Some(pin.definition_revision.as_str())
        || call.context.get("originId").and_then(Value::as_str) != Some(pin.origin_id.as_str())
        || call.context.get("definition") != Some(&view)
    {
        return Err(error());
    }
    if call
        .proposal
        .get("reason")
        .and_then(Value::as_str)
        .is_none_or(|s| s.trim().is_empty())
    {
        return Ok(result("rejected", Some("reasonRequired"), None));
    }
    let Some(evidence) = call
        .context
        .get("evidence")
        .and_then(Value::as_array)
        .filter(|v| !v.is_empty())
    else {
        return Ok(result("rejected", Some("noEvidence"), None));
    };
    let evidence_ids: BTreeSet<&str> = evidence
        .iter()
        .filter_map(|v| v.get("id").and_then(Value::as_str))
        .collect();
    if call
        .proposal
        .get("evidenceIds")
        .and_then(Value::as_array)
        .is_none_or(|ids| {
            ids.is_empty()
                || ids
                    .iter()
                    .any(|v| v.as_str().is_none_or(|id| !evidence_ids.contains(id)))
        })
    {
        return Ok(result("rejected", Some("noEvidence"), None));
    }
    let Some(ops) = call.proposal.get("patch").and_then(operations) else {
        return Ok(result("rejected", Some("invalidPatch"), None));
    };
    if ops.is_empty() {
        return Ok(result("noChange", None, None));
    }
    let before = view.clone();
    if patch::apply(&mut view, &ops).is_err() {
        return Ok(result("rejected", Some("invalidPatch"), None));
    }
    let mut excluded = protected(document, call.extra_excluded);
    if let Some(ids) = call
        .context
        .get("excludedNodeIds")
        .and_then(Value::as_array)
    {
        for id in ids {
            excluded.insert(id.as_str().ok_or_else(error)?.to_owned());
        }
    }
    // Include newly introduced and retargeted improvement nodes as well as old ones.
    if let Ok(after) = serde_json::from_value::<noko_workflow::model::AuthoredWorkflow>(
        view["workflow.json"].clone(),
    ) {
        for node in after.nodes.iter().chain(&after.node_registry) {
            if matches!(
                plugin_id(node),
                Some("noko/improve-workflow-context" | "noko/improve-workflow-apply")
            ) {
                excluded.insert(node.id.to_string());
            }
        }
    }
    if footprint(&before["workflow.json"], &excluded)
        != footprint(&view["workflow.json"], &excluded)
    {
        return Ok(result("rejected", Some("targetsImprovementNode"), None));
    }
    let files = Document::files_from_view(&view, &document.authored_files).map_err(|_| error())?;
    let replacement = files.get("workflow.json").ok_or_else(error)?.as_bytes();
    if replacement == raw.as_bytes() {
        return Ok(result("unchanged", None, Some(&pin.definition_revision)));
    }
    let Ok(source) = validate_authored_bytes(replacement) else {
        return Ok(result("rejected", Some("invalidWorkflow"), None));
    };
    if source.id != *call.workflow {
        return Ok(result("rejected", Some("invalidWorkflow"), None));
    }
    let Ok(graph) = WorkflowDefinition::materialize(source) else {
        return Ok(result("rejected", Some("invalidWorkflow"), None));
    };
    if DefaultValidator
        .validate_with_payloads(graph, &document.runtime.node_payloads, call.validation)
        .is_err()
    {
        return Ok(result("rejected", Some("invalidWorkflow"), None));
    }
    let new_revision = revision(replacement);
    let query = WorkflowQuery {
        scope: WorkflowScope::User,
        name: call.workflow.to_string(),
        origin_id: Some(pin.origin_id.clone()),
        include_deactivated: false,
    };
    let rev = writer(pin, &query, raw.as_bytes(), replacement)?;
    if rev != new_revision {
        return Err(error());
    }
    Ok(result("applied", None, Some(&rev)))
}

#[cfg(all(test, unix))]
#[path = "improve_apply_tests.rs"]
mod tests;
