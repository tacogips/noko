use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_workflow::model::{
    StepId, Transition, TransitionLabel, TransitionTarget, WorkflowGraph, is_unconditional_label,
};
use serde::Deserialize;
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Core.WorkflowGraph",
        function: "corridorCandidate",
        kind: AdapterKind::Relational {
            call: corridor,
            relation: same_corridor,
            why: "Selecting from an empty target set exercises the candidate including its starting step; fuel bounds the returned path.",
        },
    },
    AdapterEntry {
        module: "Core.WorkflowGraph",
        function: "terminalCorridor",
        kind: AdapterKind::Relational {
            call: corridor,
            relation: same_corridor,
            why: "The returned Rust corridor is restricted to paths within the model's fuel.",
        },
    },
    AdapterEntry {
        module: "Core.WorkflowGraph",
        function: "outTransitions",
        kind: AdapterKind::Direct { call: outgoing },
    },
    AdapterEntry {
        module: "Core.WorkflowGraph",
        function: "nextUnconditionalLocal",
        kind: AdapterKind::Direct { call: next },
    },
    AdapterEntry {
        module: "Core.WorkflowGraph",
        function: "acyclicRemainingStepBound",
        kind: AdapterKind::KnownDivergence {
            call: bound,
            relation: rust_at_most_lean,
            finding: "P9-DIV-CORE-GRAPH-01: Lean counts graph steps for any start; Rust rejects invalid identifiers and returns no bound for missing steps or reachable cycles. On valid acyclic graphs Rust counts the longest reachable path, bounded by Lean’s step count.",
            applies: |_| true,
        },
    },
    AdapterEntry {
        module: "Core.WorkflowGraph",
        function: "isUnconditionalLabel",
        kind: AdapterKind::Direct { call: label },
    },
];

#[derive(Deserialize)]
struct Graph {
    steps: Vec<StepId>,
    transitions: Vec<(StepId, Edge)>,
    inheritance: Vec<(String, String)>,
}
#[derive(Deserialize)]
struct Edge {
    label: Option<TransitionLabel>,
    target: Target,
}
#[derive(Deserialize)]
#[serde(tag = "kind", content = "fields", rename_all = "camelCase")]
enum Target {
    LocalStep { step: StepId },
}
fn decode<T: serde::de::DeserializeOwned>(v: &Value) -> Result<T, AdapterError> {
    serde_json::from_value(v.clone()).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn field<'a>(v: &'a Value, k: &str) -> Result<&'a Value, AdapterError> {
    v.get(k).ok_or_else(|| AdapterError::Decode(k.into()))
}
fn graph(v: &Value) -> Result<(WorkflowGraph, Vec<Value>), AdapterError> {
    let raw = field(v, "g")?;
    let parsed: Graph = decode(raw)?;
    let _ = parsed.inheritance;
    let encoded: Vec<Value> = raw["transitions"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("transitions".into()))?
        .iter()
        .map(|pair| pair[1].clone())
        .collect();
    let transitions = parsed
        .transitions
        .into_iter()
        .map(|(from_step_id, edge)| {
            let Target::LocalStep { step } = edge.target;
            Transition {
                from_step_id,
                target: TransitionTarget::Local {
                    to_step_id: step,
                    condition: None,
                    label: edge.label,
                },
            }
        })
        .collect();
    Ok((
        WorkflowGraph {
            steps: parsed.steps,
            transitions,
        },
        encoded,
    ))
}
fn label(v: &Value) -> Result<Value, AdapterError> {
    let label: Option<TransitionLabel> = decode(field(v, "a")?)?;
    Ok(json!(is_unconditional_label(label.as_ref())))
}
fn outgoing(v: &Value) -> Result<Value, AdapterError> {
    let (g, encoded) = graph(v)?;
    let s: StepId = decode(field(v, "s")?)?;
    let selected: Vec<_> = g.out_transitions(&s).collect();
    Ok(json!(
        g.transitions
            .iter()
            .zip(encoded)
            .filter_map(|(t, e)| selected
                .iter()
                .any(|candidate| std::ptr::eq(*candidate, t))
                .then_some(e))
            .collect::<Vec<_>>()
    ))
}
fn next(v: &Value) -> Result<Value, AdapterError> {
    let (g, _) = graph(v)?;
    let s: StepId = decode(field(v, "s")?)?;
    Ok(json!(g.next_unconditional_local(&s)))
}
fn corridor(v: &Value) -> Result<Value, AdapterError> {
    let (g, _) = graph(v)?;
    let start: StepId = decode(field(v, "start")?)?;
    let fuel = crate::canon::decode_u64(field(v, "fuel")?)
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let corridor = noko_loop::corridor::select_terminal_corridor(&g, &start, Some(&[]));
    Ok(json!(corridor.map(|c| c.steps).filter(
        |steps| steps.len().saturating_sub(1) as u64 <= fuel
    )))
}
fn same_corridor(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
fn bound(v: &Value) -> Result<Value, AdapterError> {
    let (g, _) = graph(v)?;
    let Ok(s) = decode::<StepId>(field(v, "_s")?) else {
        return Ok(Value::Null);
    };
    Ok(noko_loop::corridor::acyclic_remaining_step_bound(&g, &s)
        .map_or(Value::Null, |n| crate::canon::encode_u64(n as u64)))
}
fn rust_at_most_lean(args: &Value, actual: &Value, expected: &Value) -> bool {
    if actual.is_null() {
        return crate::canon::decode_u64(expected).is_ok() && missing_bound_expected(args);
    }
    match (
        crate::canon::decode_u64(actual),
        crate::canon::decode_u64(expected),
    ) {
        (Ok(a), Ok(e)) => a >= 1 && a <= e,
        _ => false,
    }
}

// Independently establish whether Rust cannot compute a bound, so a regression
// returning None for a complete acyclic graph is not masked as a divergence.
fn missing_bound_expected(args: &Value) -> bool {
    fn incomplete_or_cyclic(g: &WorkflowGraph, step: &StepId, stack: &mut Vec<StepId>) -> bool {
        if !g.steps.contains(step) || stack.contains(step) {
            return true;
        }
        stack.push(step.clone());
        let invalid = g
            .out_transitions(step)
            .any(|transition| match &transition.target {
                TransitionTarget::Local { to_step_id, .. } => {
                    incomplete_or_cyclic(g, to_step_id, stack)
                }
                _ => false,
            });
        stack.pop();
        invalid
    }

    let Ok((g, _)) = graph(args) else {
        return false;
    };
    let Ok(start) = field(args, "_s") else {
        return false;
    };
    let Ok(start) = decode::<StepId>(start) else {
        return true;
    };
    incomplete_or_cyclic(&g, &start, &mut Vec::new())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn corridor_respects_fuel_and_missing_steps() {
        let sink = json!({"fuel":"0", "start":"b", "g":{"steps":["a", "b"], "transitions":[["a", {"label":null, "target":{"kind":"localStep", "fields":{"step":"b"}}}]], "inheritance":[]}});
        assert_eq!(corridor(&sink).unwrap(), json!(["b"]));
        let mut long_path = sink.clone();
        long_path["start"] = json!("a");
        assert_eq!(corridor(&long_path).unwrap(), Value::Null);
        let mut missing = long_path;
        missing["fuel"] = json!("1");
        missing["g"]["steps"] = json!(["a"]);
        assert_eq!(corridor(&missing).unwrap(), Value::Null);
    }

    #[test]
    fn bound_represents_missing_and_cyclic_starts() {
        let empty = json!({"_s":"", "g":{"steps":[], "transitions":[], "inheritance":[]}});
        assert_eq!(bound(&empty).unwrap(), Value::Null);
        assert!(rust_at_most_lean(&empty, &Value::Null, &json!("0")));
        let missing =
            json!({"_s":"missing", "g":{"steps":["a"], "transitions":[], "inheritance":[]}});
        assert_eq!(bound(&missing).unwrap(), Value::Null);
        let cycle = json!({"_s":"a", "g":{"steps":["a"], "transitions":[["a", {"label":null, "target":{"kind":"localStep", "fields":{"step":"a"}}}]], "inheritance":[]}});
        assert_eq!(bound(&cycle).unwrap(), Value::Null);
        let valid = json!({"_s":"a", "g":{"steps":["a", "b"], "transitions":[], "inheritance":[]}});
        let actual = bound(&valid).unwrap();
        assert_eq!(actual, json!("1"));
        assert!(rust_at_most_lean(&valid, &actual, &json!("2")));
        assert!(!rust_at_most_lean(&valid, &json!("0"), &json!("2")));
        assert!(!rust_at_most_lean(&valid, &actual, &json!("0")));
        assert!(!rust_at_most_lean(&valid, &Value::Null, &json!("2")));
        assert!(rust_at_most_lean(&missing, &Value::Null, &json!("1")));
        assert!(rust_at_most_lean(&cycle, &Value::Null, &json!("1")));
    }
}
