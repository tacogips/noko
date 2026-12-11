//! Riela object-form `extends`: a derived workflow declaration and its transformation.
//!
//! A derived document carries only `workflowId`, `description` and `extends`.
//! The caller resolves `extends.workflowId` to a complete bundle (itself
//! possibly derived) and [`Declaration::apply`] then runs, in order:
//! string replacement over the workflow and node payloads, the derived
//! identity, `agentNodePatch` merged under `nodePatch`, and patch application.
//! This follows `WorkflowInheritanceTransformation` in Riela.

use super::{InheritanceError, validate_unique};
use crate::{
    instance::{NodePatch, PatchError, apply_node_patches},
    model::{AuthoredWorkflow, NodeId, NodeKind, WorkflowId},
    validate::{NodePayloads, ValidationIssue},
};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet};
use thiserror::Error;

/// Values under these keys name files or processes and are never rewritten.
///
/// The first seven are Riela's list. The last three are Noko execution paths,
/// which are already bound to the parent's directory when the parent is loaded.
const PRESERVED_KEYS: [&str; 10] = [
    "nodeFile",
    "stepFile",
    "promptTemplateFile",
    "systemPromptTemplateFile",
    "sessionStartPromptTemplateFile",
    "executable",
    "workingDirectory",
    "scriptPath",
    "containerfilePath",
    "contextPath",
];

/// A derived workflow could not be resolved.
#[derive(Debug, Clone, Error)]
pub enum DerivedError {
    /// The derived document itself is invalid.
    #[error("invalid derived workflow: {}", describe(.0))]
    Declaration(Vec<ValidationIssue>),
    /// The declared parent could not be opened in the permitted scope.
    #[error("workflow '{derived}' extends missing base '{base}': {reason}")]
    MissingBase {
        derived: String,
        base: String,
        reason: String,
    },
    /// String replacement produced two payloads with one node ID.
    #[error("string replacements create duplicate node id '{0}'")]
    DuplicateNode(String),
    /// The transformed documents no longer decode.
    #[error("derived workflow is invalid after string replacement: {0}")]
    Transformed(String),
    /// An inheritance patch could not be applied.
    #[error("could not apply inheritance patch: {0}")]
    Patch(#[from] PatchError),
    /// The transformed graph repeats an identifier.
    #[error(transparent)]
    Graph(#[from] InheritanceError),
}

fn describe(issues: &[ValidationIssue]) -> String {
    issues
        .iter()
        .map(|issue| format!("{}: {}", issue.path, issue.message))
        .collect::<Vec<_>>()
        .join("; ")
}

/// The identity a catalog needs before inheritance is resolved.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DocumentIdentity {
    pub id: WorkflowId,
    pub description: Option<String>,
}

fn derived_value(bytes: &[u8]) -> Option<Value> {
    let value: Value = serde_json::from_slice(bytes).ok()?;
    value.get("extends")?.is_object().then_some(value)
}

/// Whether a JSON authored document uses object-form `extends`.
#[must_use]
pub fn is_derived(bytes: &[u8]) -> bool {
    derived_value(bytes).is_some()
}

/// Read a document's identity for discovery, for plain and derived workflows.
///
/// A derived declaration is not otherwise validated here, so that loading it
/// reports its diagnostics instead of hiding the workflow.
pub fn authored_identity(bytes: &[u8]) -> Result<DocumentIdentity, serde_json::Error> {
    let error = match serde_json::from_slice::<AuthoredWorkflow>(bytes) {
        Ok(workflow) => {
            return Ok(DocumentIdentity {
                id: workflow.id,
                description: workflow.description,
            });
        }
        Err(error) => error,
    };
    let Some(value) = derived_value(bytes) else {
        return Err(error);
    };
    let Some(id) = value
        .get("workflowId")
        .and_then(Value::as_str)
        .and_then(|id| WorkflowId::new(id).ok())
    else {
        return Err(error);
    };
    Ok(DocumentIdentity {
        id,
        description: value
            .get("description")
            .and_then(Value::as_str)
            .map(str::to_owned),
    })
}

/// A parsed object-form derived workflow.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Declaration {
    pub workflow_id: WorkflowId,
    pub description: Option<String>,
    pub base_workflow_id: WorkflowId,
    pub string_replacements: BTreeMap<String, String>,
    pub agent_node_patch: Option<NodePatch>,
    pub node_patches: BTreeMap<String, NodePatch>,
}

fn invalid(issues: &mut Vec<ValidationIssue>, path: impl Into<String>, message: &str) {
    issues.push(ValidationIssue {
        path: path.into(),
        code: "invalidInheritance".into(),
        message: message.into(),
    });
}

fn identifier(
    value: Option<&Value>,
    path: &str,
    issues: &mut Vec<ValidationIssue>,
) -> Option<WorkflowId> {
    let Some(text) = value
        .and_then(Value::as_str)
        .filter(|text| !text.is_empty())
    else {
        invalid(issues, path, "must be a non-empty string");
        return None;
    };
    let safe = text.starts_with(|c: char| c.is_ascii_alphanumeric())
        && text
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'));
    let id = safe.then(|| WorkflowId::new(text).ok()).flatten();
    if id.is_none() {
        invalid(issues, path, "must be a safe workflow identifier");
    }
    id
}

fn replacements(
    value: Option<&Value>,
    issues: &mut Vec<ValidationIssue>,
) -> BTreeMap<String, String> {
    let mut result = BTreeMap::new();
    let Some(value) = value else { return result };
    let path = "/extends/stringReplacements";
    let Some(map) = value.as_object() else {
        invalid(issues, path, "must be an object");
        return result;
    };
    for (source, replacement) in map {
        if source.is_empty() {
            invalid(issues, path, "must not contain an empty source");
        } else if let Some(replacement) = replacement.as_str() {
            result.insert(source.clone(), replacement.to_owned());
        } else {
            invalid(issues, format!("{path}/{source}"), "must be a string");
        }
    }
    result
}

fn patch(value: &Value, path: &str, issues: &mut Vec<ValidationIssue>) -> Option<NodePatch> {
    let Some(map) = value.as_object() else {
        invalid(issues, path, "must be an object");
        return None;
    };
    let mut fields: Map<String, Value> = map.clone();
    // Riela accepts this binding override here but never applies it to a payload.
    if let Some(instance) = fields.remove("kaibaInstanceId")
        && !instance.is_null()
        && !instance
            .as_str()
            .is_some_and(|text| !text.trim().is_empty())
    {
        invalid(
            issues,
            format!("{path}/kaibaInstanceId"),
            "must be null or a non-empty string",
        );
        return None;
    }
    match NodePatch::decode(Value::Object(fields)) {
        Ok(patch) => Some(patch),
        Err(error) => {
            invalid(
                issues,
                path,
                &format!("contains an unsupported field or invalid value: {error}"),
            );
            None
        }
    }
}

impl Declaration {
    /// Parse a derived document; `Ok(None)` means it does not use object-form `extends`.
    pub fn parse(bytes: &[u8]) -> Result<Option<Self>, Vec<ValidationIssue>> {
        if !is_derived(bytes) {
            return Ok(None);
        }
        let value = crate::decode::decode_authored_json(bytes).map_err(|error| {
            vec![ValidationIssue {
                path: String::new(),
                code: "decode".into(),
                message: error.to_string(),
            }]
        })?;
        Self::from_value(&value)
    }

    /// Parse an already decoded document.
    pub fn from_value(value: &Value) -> Result<Option<Self>, Vec<ValidationIssue>> {
        let Some(root) = value.as_object() else {
            return Ok(None);
        };
        let Some(inherited) = root.get("extends").and_then(Value::as_object) else {
            return Ok(None);
        };
        let mut issues = Vec::new();
        for key in root.keys() {
            if !matches!(key.as_str(), "workflowId" | "description" | "extends") {
                invalid(
                    &mut issues,
                    format!("/{key}"),
                    "is not supported on a derived workflow",
                );
            }
        }
        let workflow_id = identifier(root.get("workflowId"), "/workflowId", &mut issues);
        let description = root.get("description").and_then(|value| {
            let text = value.as_str().filter(|text| !text.trim().is_empty());
            if text.is_none() {
                invalid(
                    &mut issues,
                    "/description",
                    "must be a non-empty string when provided",
                );
            }
            text.map(str::to_owned)
        });
        for key in inherited.keys() {
            if !matches!(
                key.as_str(),
                "workflowId" | "stringReplacements" | "agentNodePatch" | "nodePatch"
            ) {
                invalid(
                    &mut issues,
                    format!("/extends/{key}"),
                    "is not a supported inheritance field",
                );
            }
        }
        let base_workflow_id = identifier(
            inherited.get("workflowId"),
            "/extends/workflowId",
            &mut issues,
        );
        let string_replacements = replacements(inherited.get("stringReplacements"), &mut issues);
        let agent_node_patch = inherited
            .get("agentNodePatch")
            .and_then(|value| patch(value, "/extends/agentNodePatch", &mut issues));
        let mut node_patches = BTreeMap::new();
        if let Some(value) = inherited.get("nodePatch") {
            if let Some(map) = value.as_object() {
                for (node, value) in map {
                    let path = format!("/extends/nodePatch/{node}");
                    if let Some(patch) = patch(value, &path, &mut issues) {
                        node_patches.insert(node.clone(), patch);
                    }
                }
            } else {
                invalid(&mut issues, "/extends/nodePatch", "must be an object");
            }
        }
        match (workflow_id, base_workflow_id) {
            (Some(workflow_id), Some(base_workflow_id)) if issues.is_empty() => Ok(Some(Self {
                workflow_id,
                description,
                base_workflow_id,
                string_replacements,
                agent_node_patch,
                node_patches,
            })),
            _ => Err(issues),
        }
    }

    /// Replacement sources, longest first and then in byte order.
    fn ordered_replacements(&self) -> Vec<(&str, &str)> {
        let mut ordered: Vec<_> = self
            .string_replacements
            .iter()
            .map(|(source, target)| (source.as_str(), target.as_str()))
            .collect();
        ordered.sort_by(|a, b| b.0.len().cmp(&a.0.len()).then_with(|| a.0.cmp(b.0)));
        ordered
    }

    /// Transform a fully resolved parent into the derived workflow and payloads.
    pub fn apply(
        &self,
        base: &AuthoredWorkflow,
        payloads: &NodePayloads,
    ) -> Result<(AuthoredWorkflow, NodePayloads), DerivedError> {
        let transformed =
            |error: &dyn std::fmt::Display| DerivedError::Transformed(error.to_string());
        let ordered = self.ordered_replacements();
        let file_backed: BTreeSet<String> = base
            .nodes
            .iter()
            .chain(&base.node_registry)
            .filter(|node| {
                matches!(&node.kind, NodeKind::Registry(reference) if reference.node_file.is_some())
            })
            .map(|node| replace(node.id.as_str(), &ordered))
            .collect();
        let mut workflow = serde_json::to_value(base).map_err(|e| transformed(&e))?;
        rewrite(&mut workflow, None, &ordered);
        // The derived ID wins, so a replaced base ID is never validated.
        if let Some(fields) = workflow.as_object_mut() {
            fields.insert("id".into(), Value::String(self.workflow_id.to_string()));
        }
        let mut nodes = BTreeMap::new();
        for (id, payload) in payloads {
            let mut payload = payload.clone();
            rewrite(&mut payload, None, &ordered);
            let id = replace(id.as_str(), &ordered);
            if nodes.insert(id.clone(), payload).is_some() {
                return Err(DerivedError::DuplicateNode(id));
            }
        }
        let mut workflow: AuthoredWorkflow =
            serde_json::from_value(workflow).map_err(|e| transformed(&e))?;
        workflow.extends = None;
        if let Some(description) = &self.description {
            workflow.description = Some(description.clone());
        }
        validate_unique(&workflow)?;

        let mut effective = BTreeMap::new();
        if let Some(agent_patch) = &self.agent_node_patch {
            for node in workflow.nodes.iter().chain(&workflow.node_registry) {
                let id = node.id.as_str();
                if file_backed.contains(id) && nodes.get(id).is_some_and(is_agent_payload) {
                    effective.insert(id.to_owned(), agent_patch.clone());
                }
            }
        }
        for (node, patch) in &self.node_patches {
            let merged = effective
                .get(node)
                .map_or_else(|| patch.clone(), |earlier: &NodePatch| earlier.merge(patch));
            effective.insert(node.clone(), merged);
        }
        let patched = apply_node_patches(&effective, &nodes)?;
        let payloads = patched
            .into_iter()
            .map(|(id, payload)| {
                NodeId::new(&id)
                    .map(|id| (id, payload))
                    .map_err(|e| transformed(&e))
            })
            .collect::<Result<_, _>>()?;
        Ok((workflow, payloads))
    }
}

fn is_agent_payload(payload: &Value) -> bool {
    let absent = |key: &str| payload.get(key).is_none_or(Value::is_null);
    absent("command")
        && absent("container")
        && (absent("nodeType") || payload.get("nodeType").and_then(Value::as_str) == Some("agent"))
}

fn replace(value: &str, ordered: &[(&str, &str)]) -> String {
    ordered
        .iter()
        .fold(value.to_owned(), |text, (source, target)| {
            text.replace(source, target)
        })
}

/// Rewrite string values, never object keys. Array items inherit their key.
fn rewrite(value: &mut Value, key: Option<&str>, ordered: &[(&str, &str)]) {
    if ordered.is_empty() {
        return;
    }
    match value {
        Value::Object(map) => {
            for (key, value) in map {
                rewrite(value, Some(key), ordered);
            }
        }
        Value::Array(items) => {
            for item in items {
                rewrite(item, key, ordered);
            }
        }
        Value::String(text) if !key.is_some_and(|key| PRESERVED_KEYS.contains(&key)) => {
            *text = replace(text, ordered);
        }
        _ => {}
    }
}
