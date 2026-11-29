//! Stored task and policy records.
use crate::{
    decide::completion::CompletionContract,
    enums::{TaskState, ViolationAction},
    ids::{IntentId, TaskId},
    model::{TaskPlan, WorkflowReference},
    workspace::{CheckpointPolicy, ContextBinding},
};
use serde::{Deserialize, Serialize};

/// Inactivity detection policy.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InactivityGuard {
    pub stall_timeout_ms: u64,
    pub monitor_interval_ms: u64,
    pub heartbeat_backends: Vec<String>,
}
/// Convergence thresholds.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConvergenceGuard {
    pub max_gate_visits: Option<u64>,
    pub max_repeated_finding_rounds: Option<u64>,
}
/// Total execution ceilings.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BudgetGuard {
    pub max_attempts: Option<u64>,
    pub max_total_tokens: Option<u64>,
    pub max_wall_clock_ms: Option<u64>,
    pub max_proposals: Option<u64>,
}
/// Lease duration and heartbeat interval.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LeasePolicy {
    pub ttl_ms: u64,
    pub heartbeat_ms: u64,
}
impl Default for LeasePolicy {
    fn default() -> Self {
        Self {
            ttl_ms: 300_000,
            heartbeat_ms: 15_000,
        }
    }
}
/// Publication settings.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PublicationPolicy {
    pub remote: String,
    pub branch_template: String,
    pub branch_allowlist: String,
    pub allow_create_branch: bool,
}
impl Default for PublicationPolicy {
    fn default() -> Self {
        Self {
            remote: "origin".into(),
            branch_template: "noko/task/{taskId}/g{generation}".into(),
            branch_allowlist: "noko/task/*".into(),
            allow_create_branch: true,
        }
    }
}
/// Supported handover sink kind.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HandoverSinkKind {
    Store,
    GitRef,
    File,
    Command,
}
/// Handover sink configuration.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoverSinkConfig {
    pub kind: HandoverSinkKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remote: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command: Option<Vec<String>>,
}
/// Handover behavior.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoverPolicy {
    pub on_wait_signal: bool,
    pub checkpoint: CheckpointPolicy,
    pub sinks: Vec<HandoverSinkConfig>,
    pub publish: PublicationPolicy,
}
impl Default for HandoverPolicy {
    fn default() -> Self {
        Self {
            on_wait_signal: true,
            checkpoint: CheckpointPolicy::StepBoundary,
            sinks: Vec::new(),
            publish: PublicationPolicy::default(),
        }
    }
}
/// Guard configuration persisted on a task.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GuardPolicy {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub inactivity: Option<InactivityGuard>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub convergence: Option<ConvergenceGuard>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub budget: Option<BudgetGuard>,
    pub on_violation: ViolationAction,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lease: Option<LeasePolicy>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub handover: Option<HandoverPolicy>,
}
impl Default for GuardPolicy {
    fn default() -> Self {
        Self {
            inactivity: None,
            convergence: None,
            budget: None,
            on_violation: ViolationAction::Fail,
            lease: None,
            handover: None,
        }
    }
}
/// Deterministic director rules.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeterministicDirectorRules {
    pub rerun_on_adapter_failure: bool,
    pub rerun_on_node_timeout: bool,
    pub rerun_on_inactivity: bool,
    pub recover_on_gate_rejection: bool,
    pub handover_on_inactivity: bool,
}
impl Default for DeterministicDirectorRules {
    fn default() -> Self {
        Self {
            rerun_on_adapter_failure: true,
            rerun_on_node_timeout: true,
            rerun_on_inactivity: true,
            recover_on_gate_rejection: true,
            handover_on_inactivity: false,
        }
    }
}
/// Human escalation policy.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EscalationPolicy {
    pub escalate_on_guard_violation: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub escalate_after_failed_attempts: Option<u64>,
}
impl Default for EscalationPolicy {
    fn default() -> Self {
        Self {
            escalate_on_guard_violation: true,
            escalate_after_failed_attempts: None,
        }
    }
}
/// Director configuration.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DirectorPolicy {
    pub deterministic: DeterministicDirectorRules,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agent_workflow: Option<WorkflowReference>,
    pub human_escalation: EscalationPolicy,
}
/// How a task is triggered.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum TaskTrigger {
    Manual,
    Schedule {
        cron: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        timezone: Option<String>,
    },
    Event {
        binding_id: String,
    },
    Dependency,
}
/// Identity and optional capacity lane.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OwnerAssignment {
    pub identity: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lane: Option<String>,
}
/// Durable task record.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Task {
    pub id: TaskId,
    pub intent_id: IntentId,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_id: Option<TaskId>,
    pub depends_on: Vec<TaskId>,
    pub title: String,
    pub instruction: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plan: Option<TaskPlan>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context: Option<ContextBinding>,
    pub completion: CompletionContract,
    #[serde(rename = "guard")]
    pub guard: GuardPolicy,
    pub director: DirectorPolicy,
    pub trigger: TaskTrigger,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub owner: Option<OwnerAssignment>,
    pub state: TaskState,
    pub version: u64,
    pub fence: u64,
}
impl Task {
    /// Create a draft task with default policies and no dependencies.
    #[must_use]
    pub fn new(id: TaskId, intent_id: IntentId, title: String, instruction: String) -> Self {
        Self {
            id,
            intent_id,
            parent_id: None,
            depends_on: Vec::new(),
            title,
            instruction,
            plan: None,
            context: None,
            completion: CompletionContract::default(),
            guard: GuardPolicy::default(),
            director: DirectorPolicy::default(),
            trigger: TaskTrigger::Manual,
            owner: None,
            state: TaskState::Draft,
            version: 1,
            fence: 0,
        }
    }
}
