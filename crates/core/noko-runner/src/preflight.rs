//! Read-only workflow validation and step-budget selection.

mod loop_policy;

use noko_workflow::{
    model::{StallRecoveryPolicy, WorkflowDefinition},
    requirements::{self, Requirement},
    validate::{
        DefaultValidator, NodePayloads, ValidatedWorkflow, ValidationContext, ValidationIssue,
        validate_entry_modes, validate_request_stall_override,
    },
};

/// Origin of the effective execution budget.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StepBudgetSource {
    Cli,
    ComputedDefault,
}

/// Maximum permitted step dispatches and its origin.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StepBudget {
    pub maximum: u64,
    pub source: StepBudgetSource,
}

/// Inputs needed to validate a workflow without accessing a session store.
pub struct PreflightRequest<'a> {
    pub definition: WorkflowDefinition,
    pub payloads: &'a NodePayloads,
    pub fresh: bool,
    pub resume: bool,
    pub rerun: bool,
    pub max_steps: Option<u64>,
    /// Loop allowance override; zero selects the authored allowance or its default.
    pub max_loop_iterations: u64,
    pub stall_recovery: Option<&'a StallRecoveryPolicy>,
    pub supports_live_cross_workflow: bool,
}

/// A validated workflow paired with the budget chosen before session creation.
#[derive(Debug, Clone, PartialEq)]
pub struct ValidatedRun {
    pub workflow: ValidatedWorkflow,
    pub budget: StepBudget,
}

/// Preflight errors preserve validator diagnostics and unsupported capabilities.
#[derive(Debug, Clone, PartialEq, thiserror::Error)]
pub enum PreflightError {
    #[error("invalid workflow")]
    InvalidWorkflow(Vec<ValidationIssue>),
    #[error("workflow requires unsupported capabilities")]
    UnsupportedFeatures(Vec<Requirement>),
    /// A required loop policy denies a step; the message names the first denial.
    #[error("{0}")]
    PolicyBlocked(String),
}

/// Determine a budget without overflowing on large workflow settings.
#[must_use]
pub fn resolve_step_budget(max_steps: Option<u64>, step_count: usize, max_loop: u64) -> StepBudget {
    match max_steps {
        Some(maximum) => StepBudget {
            maximum,
            source: StepBudgetSource::Cli,
        },
        None => StepBudget {
            maximum: u64::try_from(step_count)
                .unwrap_or(u64::MAX)
                .saturating_add(max_loop)
                .max(1),
            source: StepBudgetSource::ComputedDefault,
        },
    }
}

/// Validate entry mode, capability requirements, workflow, and request override.
///
/// This function takes no session store, so errors cannot create session rows.
pub fn preflight(
    request: PreflightRequest<'_>,
    context: &ValidationContext<'_>,
) -> Result<ValidatedRun, PreflightError> {
    validate_entry_modes(request.fresh, request.resume, request.rerun)
        .map_err(|issue| PreflightError::InvalidWorkflow(vec![issue]))?;
    let unsupported = requirements::unsupported_features(
        &request.definition,
        request.supports_live_cross_workflow,
    );
    if !unsupported.is_empty() {
        return Err(PreflightError::UnsupportedFeatures(unsupported));
    }
    let workflow = DefaultValidator
        .validate_with_payloads(request.definition, request.payloads, context)
        .map_err(PreflightError::InvalidWorkflow)?;
    if let Some(denial) = loop_policy::first_denial(&workflow, request.payloads) {
        return Err(PreflightError::PolicyBlocked(denial));
    }
    if let Some(override_policy) = request.stall_recovery {
        validate_request_stall_override(&workflow.definition, override_policy)
            .map_err(PreflightError::InvalidWorkflow)?;
    }
    let budget = resolve_step_budget(
        request.max_steps,
        workflow.steps.len(),
        if request.max_loop_iterations == 0 {
            workflow.definition.effective_loop_limit()
        } else {
            request.max_loop_iterations
        },
    );
    Ok(ValidatedRun { workflow, budget })
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_workflow::{model::NodeId, validate::PluginCatalog};
    use serde_json::json;

    fn definition(value: serde_json::Value) -> WorkflowDefinition {
        WorkflowDefinition::materialize(serde_json::from_value(value).unwrap()).unwrap()
    }

    fn request<'a>(
        definition: WorkflowDefinition,
        payloads: &'a NodePayloads,
    ) -> PreflightRequest<'a> {
        PreflightRequest {
            definition,
            payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: None,
            max_loop_iterations: 3,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        }
    }

    #[test]
    fn budget_sources_and_saturation() {
        assert_eq!(
            resolve_step_budget(None, 0, 0),
            StepBudget {
                maximum: 1,
                source: StepBudgetSource::ComputedDefault
            }
        );
        assert_eq!(resolve_step_budget(None, 2, 3).maximum, 5);
        assert_eq!(
            resolve_step_budget(Some(9), 2, 3),
            StepBudget {
                maximum: 9,
                source: StepBudgetSource::Cli
            }
        );
        assert_eq!(resolve_step_budget(None, 1, u64::MAX).maximum, u64::MAX);
    }

    #[test]
    fn validates_before_returning_a_run() {
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let def = definition(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]}));
        let payloads = NodePayloads::new();
        let result = preflight(request(def.clone(), &payloads), &context).unwrap();
        assert_eq!(result.budget.maximum, 4);
        let mut conflict = request(def.clone(), &payloads);
        conflict.resume = true;
        assert!(matches!(
            preflight(conflict, &context),
            Err(PreflightError::InvalidWorkflow(_))
        ));
        let bad_payloads =
            NodePayloads::from([(NodeId::new("n").unwrap(), json!({"prompt":false}))]);
        assert!(matches!(
            preflight(request(def.clone(), &bad_payloads), &context),
            Err(PreflightError::InvalidWorkflow(_))
        ));
        let bad_stall = StallRecoveryPolicy {
            check_interval_seconds: Some(0),
            ..Default::default()
        };
        let mut override_request = request(def, &payloads);
        override_request.stall_recovery = Some(&bad_stall);
        assert!(matches!(
            preflight(override_request, &context),
            Err(PreflightError::InvalidWorkflow(_))
        ));
    }

    #[test]
    fn unsupported_cross_workflow_fails_closed() {
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let def = definition(
            json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}], "transitions":[{"fromStepId":"n", "target":{"kind":"crossWorkflow", "workflowId":"other"}}]}),
        );
        let payloads = NodePayloads::new();
        assert!(matches!(
            preflight(request(def, &payloads), &context),
            Err(PreflightError::UnsupportedFeatures(_))
        ));
    }
}
