//! Regression coverage for authored loop metadata which omits convergence settings.
use noko_loop::{
    budget::{BudgetState, BudgetViolationKind, Usage, evaluate_budget},
    policy::{EffectiveConvergencePolicy, PolicyContext, effective_convergence_policy},
};
use noko_workflow::loop_model::{Convergence, Metadata};
use serde_json::{Value, json};

fn metadata(value: Value) -> Metadata {
    serde_json::from_value(value).unwrap()
}

const GATED: PolicyContext = PolicyContext {
    has_review_gate: true,
};

#[test]
fn omitted_convergence_defaults_on_and_only_explicit_false_disables_it() {
    let omitted = metadata(json!({"budget": {"maxTotalTokens": 10}}));
    assert_eq!(
        effective_convergence_policy(&omitted, &GATED),
        EffectiveConvergencePolicy::Default(Convergence::default())
    );
    let empty = metadata(json!({"convergence": {}}));
    assert_eq!(
        effective_convergence_policy(&empty, &GATED),
        EffectiveConvergencePolicy::Default(Convergence::default())
    );
    let enabled = metadata(json!({"convergence": {"enabled": true}}));
    assert_eq!(
        effective_convergence_policy(&enabled, &GATED),
        EffectiveConvergencePolicy::Authored(enabled.convergence.clone())
    );
    let disabled = metadata(json!({"convergence": {"enabled": false}}));
    assert_eq!(
        effective_convergence_policy(&disabled, &GATED),
        EffectiveConvergencePolicy::Disabled
    );
}

#[test]
fn zero_token_budget_allows_zero_usage_and_reports_the_first_token_once() {
    let budget = metadata(json!({"budget": {"maxTotalTokens": 0}})).budget;
    let mut state = BudgetState::default();
    let usage = |total_tokens| Usage {
        total_tokens: Some(total_tokens),
        ..Usage::default()
    };
    assert_eq!(evaluate_budget(&budget, &usage(0), &mut state), None);
    assert_eq!(
        evaluate_budget(&budget, &usage(1), &mut state).map(|violation| violation.kind),
        Some(BudgetViolationKind::TokensExceeded)
    );
    assert_eq!(evaluate_budget(&budget, &usage(1), &mut state), None);
}
