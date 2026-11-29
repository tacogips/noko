//! Intent and workflow plan records.
use crate::{
    enums::{IntentState, WorkOrigin},
    ids::IntentId,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// A natural-language criterion and its judging gates.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AcceptanceCriterion {
    pub id: String,
    pub statement: String,
    pub gate_ids: Vec<String>,
}

/// Capability and context restrictions for an intent.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IntentConstraints {
    pub capabilities: Vec<String>,
    pub allowed_contexts: Vec<String>,
}

/// A user's desired outcome.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Intent {
    pub id: IntentId,
    pub title: String,
    pub instruction: String,
    pub constraints: IntentConstraints,
    pub acceptance: Vec<AcceptanceCriterion>,
    pub origin: WorkOrigin,
    pub state: IntentState,
}

/// A registered workflow definition.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkflowReference {
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workflow_definition_dir: Option<String>,
}

/// A temporary workflow definition.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TemporaryWorkflowPlan {
    pub name: String,
    pub definition: Value,
}

/// Workflow selected for a task.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum TaskPlan {
    Workflow {
        workflow: WorkflowReference,
    },
    TemporaryWorkflow {
        temporary_workflow: TemporaryWorkflowPlan,
    },
}
