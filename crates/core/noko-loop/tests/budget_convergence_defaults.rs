//! Regression coverage for authored loop metadata which omits convergence settings.
use noko_loop::{
    budget::{BudgetState, BudgetViolationKind, Usage, evaluate_budget},
    policy::{EffectiveConvergencePolicy, effective_convergence_policy},
};
use noko_workflow::loop_model::{Convergence, Metadata};
use serde_json::{Value, json};

fn metadata(value: Value) -> Metadata {
    serde_json::from_value(value).unwrap()
}

/// Riela parity (`1ef4e014`): only a workflow without a `loop` block gets the
/// default guard; an authored block without a `convergence` object enforces nothing.
#[test]
fn only_missing_loop_metadata_defaults_on_and_explicit_false_disables_it() {
    assert_eq!(
        effective_convergence_policy(None, false),
        EffectiveConvergencePolicy::Default(Convergence::default())
    );
    assert_eq!(
        effective_convergence_policy(None, true),
        EffectiveConvergencePolicy::Disabled
    );
    let omitted = metadata(json!({"budget": {"maxTotalTokens": 10}}));
    assert_eq!(
        effective_convergence_policy(Some(&omitted), false),
        EffectiveConvergencePolicy::AuthoredInactive
    );
    // An authored (even empty) convergence object is enabled.
    let empty = metadata(json!({"convergence": {}}));
    assert_eq!(
        effective_convergence_policy(Some(&empty), false),
        EffectiveConvergencePolicy::Declared(empty.convergence.clone())
    );
    let enabled = metadata(json!({"convergence": {"enabled": true}}));
    assert_eq!(
        effective_convergence_policy(Some(&enabled), false),
        EffectiveConvergencePolicy::Declared(enabled.convergence.clone())
    );
    let disabled = metadata(json!({"convergence": {"enabled": false}}));
    assert_eq!(
        effective_convergence_policy(Some(&disabled), false),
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
