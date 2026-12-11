use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_loop::{
    Budget, Metadata,
    budget::{BudgetPhase, BudgetState, BudgetViolationKind, Usage, evaluate_budget},
    policy::{EffectiveConvergencePolicy, contains_nested_process, effective_convergence_policy},
};
use serde_json::{Value, json};
const MODULE: &str = "Core.LoopPolicy";
macro_rules! entry {
    ($name:literal, $kind:expr) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: $kind,
        }
    };
}
macro_rules! helper {
    ($name:literal) => {
        AdapterKind::Exempt(Exemption::ModelHelper { covered_by: $name })
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    entry!("stripToken", helper!("matchesProcessToken")),
    entry!("matchHere", helper!("matchesProcessToken")),
    entry!("scanToken", helper!("matchesProcessToken")),
    entry!("matchesProcessToken", AdapterKind::Direct { call: token }),
    entry!(
        "effectiveConvergencePolicy",
        AdapterKind::Direct { call: policy }
    ),
    entry!(
        "checkBudget",
        AdapterKind::Relational {
            call: budget,
            relation: budget_relation,
            why: "StepBoundary checks tokens and wall time; Lean also checks attempts, which Rust checks at entry."
        }
    ),
    entry!(
        "recordBudgetCheck",
        AdapterKind::Relational {
            call: record,
            relation: record_relation,
            why: "A seeded emitted latch controls whether Rust emits a synthetic token-budget violation."
        }
    ),
    entry!("isDelim", helper!("matchesProcessToken")),
    entry!("exceeds", helper!("checkBudget")),
];
fn field<'a>(v: &'a Value, k: &str) -> Result<&'a Value, AdapterError> {
    v.get(k).ok_or_else(|| AdapterError::Decode(k.into()))
}
fn num(v: &Value) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(v).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn optional(v: &Value) -> Result<Option<u64>, AdapterError> {
    if v.is_null() {
        Ok(None)
    } else {
        num(v).map(Some)
    }
}
fn token(v: &Value) -> Result<Value, AdapterError> {
    let cmd = field(v, "cmd")?
        .as_str()
        .ok_or_else(|| AdapterError::Decode("cmd".into()))?;
    let target = field(v, "target")?
        .as_str()
        .ok_or_else(|| AdapterError::Decode("target".into()))?;
    if !cmd.is_ascii()
        || !target.is_ascii()
        || target
            .chars()
            .any(|c| c.is_ascii_whitespace() || ";&|()".contains(c))
    {
        return Err(AdapterError::Domain(
            "ASCII token without delimiters required".into(),
        ));
    }
    Ok(json!(contains_nested_process(cmd, target)))
}
fn policy(v: &Value) -> Result<Value, AdapterError> {
    let flag = |name: &str| {
        field(v, name)?
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(name.into()))
    };
    let e = field(v, "authoredEnabled")?;
    let enabled = if e.is_null() {
        None
    } else {
        Some(
            e.as_bool()
                .ok_or_else(|| AdapterError::Decode("authoredEnabled".into()))?,
        )
    };
    let mut m = Metadata::default();
    m.convergence.enabled = enabled;
    m.convergence.max_gate_visits = num(field(v, "authoredMaxVisits")?)?;
    m.convergence.max_repeated_finding_rounds = num(field(v, "authoredMaxRepeated")?)?;
    let metadata = flag("hasLoopBlock")?.then_some(&m);
    let (kind, fields) = match effective_convergence_policy(metadata, flag("disableDefault")?) {
        EffectiveConvergencePolicy::AuthoredInactive => ("authoredInactive", json!({})),
        EffectiveConvergencePolicy::Disabled => ("disabled", json!({})),
        EffectiveConvergencePolicy::Declared(c) => (
            "declared",
            json!({"maxVisits":c.max_gate_visits.to_string(),"maxRepeated":c.max_repeated_finding_rounds.to_string()}),
        ),
        EffectiveConvergencePolicy::Default(c) => (
            "defaultPolicy",
            json!({"maxVisits":c.max_gate_visits.to_string(),"maxRepeated":c.max_repeated_finding_rounds.to_string()}),
        ),
    };
    Ok(json!({"kind":kind,"fields":fields}))
}
fn budget(v: &Value) -> Result<Value, AdapterError> {
    let c = field(v, "cfg")?;
    let u = field(v, "usage")?;
    let b = Budget {
        max_total_tokens: optional(field(c, "maxTotalTokens")?)?,
        max_wall_clock_ms: optional(field(c, "maxWallClockMs")?)?,
        max_session_attempts: optional(field(c, "maxSessionAttempts")?)?,
        ..Default::default()
    };
    let usage = Usage {
        total_tokens: optional(field(u, "totalTokens")?)?,
        wall_clock_ms: optional(field(u, "wallClockMs")?)?,
        attempt_number: num(field(u, "attemptNumber")?)?,
        ..Default::default()
    };
    let mut s = BudgetState::default();
    let result = evaluate_budget(&b, &usage, &mut s);
    let entry_usage = Usage {
        phase: BudgetPhase::Entry,
        ..usage
    };
    let entry = evaluate_budget(&b, &entry_usage, &mut BudgetState::default());
    let kind = match result.map(|x| x.kind) {
        None => "none",
        Some(BudgetViolationKind::TokensExceeded) => "tokensExceeded",
        Some(BudgetViolationKind::WallClockExceeded) => "wallClockExceeded",
        Some(BudgetViolationKind::AttemptsExceeded) => "attemptsExceeded",
    };
    Ok(
        json!({"step": {"kind":kind,"fields":{}}, "entryAttempts": matches!(entry.map(|x| x.kind), Some(BudgetViolationKind::AttemptsExceeded))}),
    )
}
fn budget_relation(input: &Value, actual: &Value, expected: &Value) -> bool {
    let expected_kind = expected.get("kind").and_then(Value::as_str);
    let step_matches = if expected_kind == Some("attemptsExceeded") {
        actual.get("step") == Some(&json!({"kind":"none", "fields":{}}))
    } else {
        actual.get("step") == Some(expected)
    };
    let entry_expected = (|| {
        let cfg = field(input, "cfg").ok()?;
        let usage = field(input, "usage").ok()?;
        let limit = optional(field(cfg, "maxSessionAttempts").ok()?).ok()?;
        let attempts = num(field(usage, "attemptNumber").ok()?).ok()?;
        Some(limit.is_some_and(|limit| attempts > limit))
    })();
    step_matches && actual.get("entryAttempts").and_then(Value::as_bool) == entry_expected
}
fn record(v: &Value) -> Result<Value, AdapterError> {
    let emitted = field(field(v, "st")?, "emitted")?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("emitted".into()))?;
    let kind = field(field(v, "v")?, "kind")?
        .as_str()
        .ok_or_else(|| AdapterError::Decode("kind".into()))?;
    let b = Budget {
        max_total_tokens: Some(0),
        ..Default::default()
    };
    let usage = Usage {
        total_tokens: Some(if kind == "none" { 0 } else { 1 }),
        ..Default::default()
    };
    let mut state = BudgetState { emitted };
    let fired = evaluate_budget(&b, &usage, &mut state).is_some();
    Ok(json!([{"emitted":state.emitted},fired]))
}
fn record_relation(_: &Value, a: &Value, e: &Value) -> bool {
    a == e
}
