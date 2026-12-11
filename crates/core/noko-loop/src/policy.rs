//! Pure preflight and step policy evaluation.
use crate::{Convergence, Metadata, Policies};
use std::path::{Component, Path};
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EffectiveConvergencePolicy {
    /// An authored `loop.convergence` object that is enabled.
    Declared(Convergence),
    /// A `loop` block without convergence enforces nothing.
    AuthoredInactive,
    Disabled,
    /// No `loop` block: the synthesized default guard.
    Default(Convergence),
}

/// Runtime policy selection (Riela `1ef4e014`). `disable_default` applies only
/// to a workflow without a `loop` block.
#[must_use]
pub fn effective_convergence_policy(
    metadata: Option<&Metadata>,
    disable_default: bool,
) -> EffectiveConvergencePolicy {
    match metadata {
        Some(metadata) => match metadata.convergence.enabled {
            None => EffectiveConvergencePolicy::AuthoredInactive,
            Some(true) => EffectiveConvergencePolicy::Declared(metadata.convergence.clone()),
            Some(false) => EffectiveConvergencePolicy::Disabled,
        },
        None if disable_default => EffectiveConvergencePolicy::Disabled,
        None => EffectiveConvergencePolicy::Default(Convergence::default()),
    }
}
fn delim(c: char) -> bool {
    c.is_whitespace() || matches!(c, ';' | '&' | '|' | '(' | ')')
}
#[must_use]
pub fn contains_nested_process(command: &str, name: &str) -> bool {
    !name.is_empty()
        && command
            .split(delim)
            .any(|token| token.to_lowercase() == name.to_lowercase())
}
#[derive(Debug, Clone, Default)]
pub struct PreflightRequest {
    pub write_roots: Vec<String>,
    pub backend: Option<String>,
    pub network: bool,
    pub redacted: bool,
    pub command: Option<String>,
    pub process_name: Option<String>,
}
pub type StepPolicyInput = PreflightRequest;
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PolicyViolation {
    WriteRoot(String),
    Backend(String),
    Network,
    Redaction,
    NestedProcess,
}
fn safe_path(path: &Path) -> bool {
    !path.components().any(|c| matches!(c, Component::ParentDir))
}
#[must_use]
pub fn evaluate_preflight(policy: &Policies, request: &PreflightRequest) -> Vec<PolicyViolation> {
    let mut violations = vec![];
    for root in &request.write_roots {
        let path = Path::new(root);
        if !safe_path(path)
            || !policy
                .mutation
                .allowed_write_roots
                .iter()
                .any(|allowed| safe_path(Path::new(allowed)) && path.starts_with(allowed))
        {
            violations.push(PolicyViolation::WriteRoot(root.clone()));
        }
    }
    if let Some(backend) = &request.backend
        && !policy.process.allowed_backends.contains(backend)
    {
        violations.push(PolicyViolation::Backend(backend.clone()));
    }
    if request.network && !policy.network.allowed {
        violations.push(PolicyViolation::Network);
    }
    if policy.redaction.required && !request.redacted {
        violations.push(PolicyViolation::Redaction);
    }
    if !policy.process.allow_nested
        && request
            .command
            .as_deref()
            .zip(request.process_name.as_deref())
            .is_some_and(|(cmd, name)| contains_nested_process(cmd, name))
    {
        violations.push(PolicyViolation::NestedProcess);
    }
    violations
}
#[must_use]
pub fn evaluate_step(policy: &Policies, step: &StepPolicyInput) -> Vec<PolicyViolation> {
    evaluate_preflight(policy, step)
}
