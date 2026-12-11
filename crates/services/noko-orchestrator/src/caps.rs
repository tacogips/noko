//! Launch capabilities, approvals and content-bound launch plans.
use std::path::PathBuf;

use noko_tasks::{TopicId, TopicSandboxCeiling, WorkspaceSyncMode};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::ids::{AttemptId, DroneId, OutputRefId};

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkflowCaps {
    pub writes_workspace: bool,
    pub runs_mutating_command: bool,
    pub mutating_plugin: bool,
}
impl WorkflowCaps {
    #[must_use]
    pub fn is_mutating(&self) -> bool {
        self.writes_workspace || self.runs_mutating_command || self.mutating_plugin
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum WorkflowOrigin {
    Registered,
    Archetype,
    Generated,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum WorkspaceSnapshot {
    None,
    Local {
        root: PathBuf,
    },
    Worktree {
        path: PathBuf,
        branch: String,
        base_commit: String,
    },
    Remote {
        mode: WorkspaceSyncMode,
        base_commit: String,
    },
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum Executor {
    Local,
    Remote(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct LaunchDigest(pub String);

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LaunchInputs {
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub payloads: noko_workflow::validate::NodePayloads,
    pub workflow_sha256: String,
    pub params: Value,
    pub workspace_snapshot: WorkspaceSnapshot,
    pub executor: Executor,
    pub effective_policy: TopicSandboxCeiling,
}
impl LaunchDigest {
    /// Hash recursively sorted JSON, so map insertion order cannot change an approval.
    pub fn compute(inputs: &LaunchInputs) -> Result<Self, serde_json::Error> {
        fn canonical(value: Value) -> Value {
            match value {
                Value::Object(map) => {
                    let sorted: std::collections::BTreeMap<_, _> =
                        map.into_iter().map(|(k, v)| (k, canonical(v))).collect();
                    Value::Object(sorted.into_iter().collect())
                }
                Value::Array(items) => Value::Array(items.into_iter().map(canonical).collect()),
                other => other,
            }
        }
        let bytes = serde_json::to_vec(&canonical(serde_json::to_value(inputs)?))?;
        let hash = ring::digest::digest(&ring::digest::SHA256, &bytes);
        let mut result = String::with_capacity(64);
        use std::fmt::Write;
        for byte in hash.as_ref() {
            let _ = write!(result, "{byte:02x}");
        }
        Ok(Self(result))
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ApprovalIssuer {
    Human,
    Policy,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ApprovalToken {
    pub grant_id: String,
    pub digest: LaunchDigest,
    pub revoked: bool,
    pub issuer: ApprovalIssuer,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolvedLaunchPlan {
    pub drone_id: DroneId,
    pub attempt: AttemptId,
    pub topic: TopicId,
    pub origin: WorkflowOrigin,
    pub definition: Value,
    #[serde(default)]
    pub payloads: noko_workflow::validate::NodePayloads,
    pub definition_sha256: String,
    pub params: Value,
    pub caps: WorkflowCaps,
    pub static_valid: bool,
    pub policy_satisfied: bool,
    pub effective_policy: TopicSandboxCeiling,
    pub workspace: WorkspaceSnapshot,
    pub executor: Executor,
    pub previous_outputs: Vec<OutputRefId>,
    pub digest: LaunchDigest,
}
#[must_use]
pub fn can_execute_launch(plan: &ResolvedLaunchPlan, approval: Option<&ApprovalToken>) -> bool {
    if !plan.static_valid || !plan.policy_satisfied {
        return false;
    }
    if !plan.caps.is_mutating() {
        return true;
    }
    approval.is_some_and(|token| {
        !token.revoked
            && token.digest == plan.digest
            && (plan.origin != WorkflowOrigin::Generated || token.issuer == ApprovalIssuer::Human)
    })
}
