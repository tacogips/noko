//! Authored step loop metadata and step failure policy, following Riela.
//!
//! Both stay in `StepRef::attributes` so authored serialization is unchanged.

use serde::{Deserialize, Serialize};

use crate::model::{AuthoredWorkflow, NodeRole, StepRef};

/// How a step failure affects the session.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum StepFailurePolicy {
    /// The failure ends the session.
    #[default]
    Fail,
    /// The failure is recorded and the unlabeled transition is followed.
    Advisory,
}

/// Step-level loop role, gate identity and evidence labels.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct StepLoop {
    pub role: Option<String>,
    pub gate_id: Option<String>,
    pub evidence_tags: Option<Vec<String>>,
    pub records_changed_files: Option<bool>,
    pub records_verification: Option<bool>,
}

impl StepLoop {
    /// Riela treats a step with a gate id or the `gate` role as a gate step.
    #[must_use]
    pub fn is_gate(&self) -> bool {
        self.gate_id.is_some() || self.role.as_deref() == Some("gate")
    }
}

/// The step failure policy; absent or unrecognized values keep the failing default.
#[must_use]
pub fn failure_policy(step: &StepRef) -> StepFailurePolicy {
    step.attributes
        .get("failurePolicy")
        .and_then(|value| serde_json::from_value(value.clone()).ok())
        .unwrap_or_default()
}

/// Typed step loop metadata, when authored and well formed.
#[must_use]
pub fn step_loop(step: &StepRef) -> Option<StepLoop> {
    step.attributes
        .get("loop")
        .filter(|value| value.is_object())
        .and_then(|value| serde_json::from_value(value.clone()).ok())
}

/// Whether the step carries gate metadata.
#[must_use]
pub fn is_gate_step(step: &StepRef) -> bool {
    step_loop(step).is_some_and(|metadata| metadata.is_gate())
}

/// A step policy or loop declaration problem, as a JSON pointer and message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StepPolicyIssue {
    pub path: String,
    pub message: String,
}

fn report(issues: &mut Vec<StepPolicyIssue>, path: String, message: impl Into<String>) {
    issues.push(StepPolicyIssue {
        path,
        message: message.into(),
    });
}

/// Riela's step loop, failure policy, gate and convergence rules.
#[must_use]
pub fn check(workflow: &AuthoredWorkflow) -> Vec<StepPolicyIssue> {
    let mut issues = Vec::new();
    let steps = workflow.steps.as_deref().unwrap_or_default();
    let gates = workflow
        .loop_metadata
        .iter()
        .flat_map(|metadata| &metadata.gates)
        .collect::<Vec<_>>();
    let manager = workflow
        .attributes
        .get("managerStepId")
        .and_then(serde_json::Value::as_str);
    for (index, step) in steps.iter().enumerate() {
        if let Some(value) = step.attributes.get("loop") {
            let path = format!("/steps/{index}/loop");
            match step_loop(step) {
                None => report(&mut issues, path, "expected step loop metadata object"),
                Some(metadata) => {
                    if let Some(gate) = &metadata.gate_id {
                        if gate.is_empty() {
                            report(
                                &mut issues,
                                format!("{path}/gateId"),
                                "must be a non-empty string",
                            );
                        } else if !gates.is_empty() && !gates.iter().any(|item| &item.id == gate) {
                            report(
                                &mut issues,
                                format!("{path}/gateId"),
                                format!("must reference workflow.loop.gates[] entry '{gate}'"),
                            );
                        }
                    } else if value.get("gateId").is_some() {
                        report(
                            &mut issues,
                            format!("{path}/gateId"),
                            "must be a non-empty string",
                        );
                    }
                }
            }
        }
        let Some(value) = step.attributes.get("failurePolicy") else {
            continue;
        };
        let path = format!("/steps/{index}/failurePolicy");
        if !matches!(value.as_str(), Some("fail" | "advisory")) {
            report(
                &mut issues,
                path,
                "must be 'fail' or 'advisory' when provided",
            );
            continue;
        }
        if value.as_str() != Some("advisory") {
            continue;
        }
        let has_transition = !step.transitions.is_empty()
            || workflow
                .transitions
                .iter()
                .any(|transition| transition.from_step_id == step.id);
        if !has_transition {
            report(
                &mut issues,
                path.clone(),
                "'advisory' requires at least one transition because terminal steps cannot skip their output",
            );
        }
        if step.role == Some(NodeRole::Manager) || manager == Some(step.id.as_str()) {
            report(
                &mut issues,
                path,
                "'advisory' is not supported on the manager step",
            );
        }
    }
    check_loop(workflow, &mut issues);
    issues
}

fn check_loop(workflow: &AuthoredWorkflow, issues: &mut Vec<StepPolicyIssue>) {
    let Some(metadata) = &workflow.loop_metadata else {
        return;
    };
    let mut seen = std::collections::BTreeSet::new();
    for (index, gate) in metadata.gates.iter().enumerate() {
        let path = format!("/loop/gates/{index}");
        if gate.id.is_empty() {
            report(issues, format!("{path}/id"), "must be a non-empty string");
        } else if !seen.insert(gate.id.as_str()) {
            report(
                issues,
                format!("{path}/id"),
                "must be unique across workflow.loop.gates[]",
            );
        }
        // Workflows without authored steps synthesize one step per node.
        let known = match &workflow.steps {
            Some(steps) => steps.iter().any(|step| step.id.as_str() == gate.step_id),
            None => workflow
                .nodes
                .iter()
                .any(|node| node.id.as_str() == gate.step_id),
        };
        if !known {
            report(
                issues,
                format!("{path}/stepId"),
                format!("must reference workflow.steps[] entry '{}'", gate.step_id),
            );
        }
    }
    let convergence = &metadata.convergence;
    if convergence.enabled == Some(true)
        && convergence.max_gate_visits == crate::loop_model::UNBOUNDED
        && convergence.max_repeated_finding_rounds == crate::loop_model::UNBOUNDED
    {
        report(
            issues,
            "/loop/convergence".into(),
            "must define maxGateVisits or maxRepeatedFindingRounds",
        );
    }
    if convergence.enabled == Some(false)
        && (convergence.max_gate_visits != crate::loop_model::UNBOUNDED
            || convergence.max_repeated_finding_rounds != crate::loop_model::UNBOUNDED
            || convergence.on_stall != crate::loop_model::ViolationAction::Fail)
    {
        report(
            issues,
            "/loop/convergence".into(),
            "enabled false cannot be combined with convergence bounds or a non-default onStall",
        );
    }
    for (name, bound) in [
        ("maxGateVisits", convergence.max_gate_visits),
        (
            "maxRepeatedFindingRounds",
            convergence.max_repeated_finding_rounds,
        ),
    ] {
        if bound == 0 {
            report(
                issues,
                format!("/loop/convergence/{name}"),
                "must be a positive integer",
            );
        }
    }
    let process = &metadata.policies.process;
    for (name, declared) in [
        ("nestedRiela", &process.nested_riela),
        ("nestedCodex", &process.nested_codex),
    ] {
        if declared
            .as_deref()
            .is_some_and(|value| !matches!(value, "allow" | "deny" | "prompt"))
        {
            report(
                issues,
                format!("/loop/policies/process/{name}"),
                "must be 'allow', 'deny', or 'prompt'",
            );
        }
    }
    let budget = &metadata.budget;
    let bounds = [
        ("maxTotalTokens", budget.max_total_tokens),
        ("maxWallClockMs", budget.max_wall_clock_ms),
        ("maxSessionAttempts", budget.max_session_attempts),
    ];
    for (name, bound) in bounds {
        if bound == Some(0) {
            report(
                issues,
                format!("/loop/budget/{name}"),
                "must be a positive integer",
            );
        }
    }
}

/// Riela rejects warn-only enforcement on a required loop.
#[must_use]
pub fn check_required_loop(loop_value: &serde_json::Value) -> Vec<StepPolicyIssue> {
    let mut issues = Vec::new();
    if loop_value.get("budget").is_some_and(|budget| {
        ["maxTotalTokens", "maxWallClockMs", "maxSessionAttempts"]
            .iter()
            .all(|key| budget.get(*key).is_none())
    }) {
        report(
            &mut issues,
            "/loop/budget".into(),
            "must define maxTotalTokens, maxWallClockMs, or maxSessionAttempts",
        );
    }
    if loop_value
        .get("required")
        .and_then(serde_json::Value::as_bool)
        != Some(true)
    {
        return issues;
    }
    for (path, key) in [("convergence", "onStall"), ("budget", "onExceeded")] {
        if loop_value
            .get(path)
            .and_then(|value| value.get(key))
            .and_then(serde_json::Value::as_str)
            == Some("warn")
        {
            report(
                &mut issues,
                format!("/loop/{path}/{key}"),
                "warn is invalid when workflow.loop.required is true",
            );
        }
    }
    issues
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn workflow(policy: &str, transition: bool, role: &str) -> AuthoredWorkflow {
        let transitions = if transition {
            json!([{"toStepId":"done"}])
        } else {
            json!([])
        };
        serde_json::from_value(json!({"id":"w","nodes":[{"id":"n","kind":"agent"}],"steps":[
            {"id":"advisory","nodeId":"n","role":role,"failurePolicy":policy,"transitions":transitions},
            {"id":"done","nodeId":"n"}]}))
        .unwrap()
    }

    fn messages(workflow: &AuthoredWorkflow) -> Vec<(String, String)> {
        check(workflow)
            .into_iter()
            .map(|issue| (issue.path, issue.message))
            .collect()
    }

    // Mirrors WorkflowStepFailurePolicyTests.swift validation cases.
    #[test]
    fn failure_policy_rules_follow_riela() {
        let accepted = workflow("advisory", true, "worker");
        assert!(messages(&accepted).is_empty());
        assert_eq!(
            failure_policy(&accepted.steps.as_ref().unwrap()[0]),
            StepFailurePolicy::Advisory
        );
        assert!(messages(&workflow("fail", false, "worker")).is_empty());
        for (candidate, expected) in [
            (
                workflow("ignore", true, "worker"),
                "must be 'fail' or 'advisory'",
            ),
            (
                workflow("advisory", false, "worker"),
                "terminal steps cannot skip",
            ),
            (
                workflow("advisory", true, "manager"),
                "not supported on the manager step",
            ),
        ] {
            let found = messages(&candidate);
            assert_eq!(found.len(), 1, "{found:?}");
            assert_eq!(found[0].0, "/steps/0/failurePolicy");
            assert!(found[0].1.contains(expected), "{found:?}");
        }
        let mut by_id = workflow("advisory", true, "worker");
        by_id
            .attributes
            .insert("managerStepId".into(), Value::String("advisory".into()));
        assert!(messages(&by_id)[0].1.contains("manager step"));
    }

    #[test]
    fn step_loop_gate_references_are_checked() {
        let build = |step_loop: Value, gates: Value| -> AuthoredWorkflow {
            serde_json::from_value(json!({"id":"w","nodes":[{"id":"n","kind":"agent"}],
                "steps":[{"id":"s","nodeId":"n","loop":step_loop}],"loop":{"gates":gates}}))
            .unwrap()
        };
        let gates = json!([{"id":"review","stepId":"s"}]);
        assert!(
            messages(&build(
                json!({"role":"gate","gateId":"review","extra":1}),
                gates.clone()
            ))
            .is_empty()
        );
        assert!(messages(&build(json!({"gateId":"other"}), json!([]))).is_empty());
        for (value, path) in [
            (json!({"gateId":"other"}), "/steps/0/loop/gateId"),
            (json!({"gateId":""}), "/steps/0/loop/gateId"),
            (json!({"gateId":null}), "/steps/0/loop/gateId"),
            (json!({"role":3}), "/steps/0/loop"),
            (json!("gate"), "/steps/0/loop"),
        ] {
            let found = messages(&build(value.clone(), gates.clone()));
            assert_eq!(found.first().map(|f| f.0.as_str()), Some(path), "{value}");
        }
        let duplicate = json!([{"id":"a","stepId":"s"},{"id":"a","stepId":"missing"}]);
        let found = messages(&build(json!({}), duplicate));
        assert_eq!(found.len(), 2, "{found:?}");
    }

    // Riela `WorkflowLoopValidation.swift`: both bounds must be positive.
    #[test]
    fn zero_convergence_bounds_are_rejected() {
        for name in ["maxGateVisits", "maxRepeatedFindingRounds"] {
            let source = json!({"id":"w","nodes":[{"id":"n","kind":"agent"}],
                "steps":[{"id":"s","nodeId":"n"}],"loop":{"convergence":{name: 0}}});
            let authored: AuthoredWorkflow = serde_json::from_value(source.clone()).unwrap();
            let expected = (
                format!("/loop/convergence/{name}"),
                "must be a positive integer".to_owned(),
            );
            assert_eq!(messages(&authored), std::slice::from_ref(&expected));
            let issues = crate::validate::validate_authored_bytes(source.to_string().as_bytes())
                .unwrap_err();
            assert!(
                issues.iter().any(|issue| issue.path == expected.0),
                "{issues:?}"
            );
            let one = json!({"id":"w","nodes":[{"id":"n","kind":"agent"}],
                "steps":[{"id":"s","nodeId":"n"}],"loop":{"convergence":{name: 1}}});
            assert!(messages(&serde_json::from_value(one).unwrap()).is_empty());
        }
    }

    // Riela `WorkflowLoopValidation.swift`: nested-process policies are enumerated.
    #[test]
    fn nested_process_policy_values_are_enumerated() {
        for name in ["nestedRiela", "nestedCodex"] {
            let build = |value: &str| -> AuthoredWorkflow {
                serde_json::from_value(json!({"id":"w","nodes":[{"id":"n","kind":"agent"}],
                    "steps":[{"id":"s","nodeId":"n"}],
                    "loop":{"policies":{"process":{(name): value}}}}))
                .unwrap()
            };
            for value in ["allow", "deny", "prompt"] {
                assert!(messages(&build(value)).is_empty(), "{name} {value}");
            }
            assert_eq!(
                messages(&build("Deny")),
                [(
                    format!("/loop/policies/process/{name}"),
                    "must be 'allow', 'deny', or 'prompt'".to_owned()
                )]
            );
        }
    }

    #[test]
    fn convergence_presence_survives_a_round_trip() {
        let build = |loop_value: Value| -> crate::loop_model::Metadata {
            let metadata: crate::loop_model::Metadata = serde_json::from_value(loop_value).unwrap();
            serde_json::from_value(serde_json::to_value(&metadata).unwrap()).unwrap()
        };
        assert_eq!(build(json!({})).convergence.enabled, None);
        let visits = build(json!({"convergence":{"maxGateVisits":3}})).convergence;
        assert_eq!(visits.enabled, Some(true));
        assert_eq!(visits.max_gate_visits, 3);
        assert_eq!(
            visits.max_repeated_finding_rounds,
            crate::loop_model::UNBOUNDED
        );
        let disabled = build(json!({"convergence":{"enabled":false}})).convergence;
        assert_eq!(disabled.enabled, Some(false));
        let empty: AuthoredWorkflow =
            serde_json::from_value(json!({"id":"w","nodes":[],"loop":{"convergence":{}}})).unwrap();
        assert_eq!(messages(&empty)[0].0, "/loop/convergence");
    }
}
