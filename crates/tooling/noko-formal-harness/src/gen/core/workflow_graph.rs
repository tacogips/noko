//! Bounded, complete graphs with valid Rust identifiers and adequate corridor fuel.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn args(function: &str, seed: u32, shape: u8) -> Value {
    let prefix = format!("s{seed}");
    let steps: Vec<String> = (0..4).map(|i| format!("{prefix}_{i}")).collect();
    let labels = [None, Some("always"), Some("true"), Some("conditional")];
    let mut transitions = Vec::new();
    for i in 0..3 {
        if shape & (1 << i) != 0 {
            transitions.push(json!([steps[i], {"label":labels[((seed as usize) + i) % labels.len()], "target":{"kind":"localStep", "fields":{"step":steps[i+1]}}}]));
        }
    }
    if shape & 8 != 0 {
        transitions.push(json!([steps[0], {"label":null,"target":{"kind":"localStep","fields":{"step":steps[3]}}}]));
    }
    // Keep the bound domain acyclic, but explicitly exercise cycles and repeated
    // outgoing transitions in the other graph operations.
    if shape >= 16 && function != "acyclicRemainingStepBound" {
        transitions.clear();
        let edges: &[(usize, usize)] = match shape % 4 {
            0 => &[(0, 0)],
            1 => &[(0, 1), (1, 0)],
            2 => &[(0, 1), (0, 2), (1, 0)],
            _ => &[(0, 1), (1, 2), (2, 1)],
        };
        for &(from, to) in edges {
            transitions.push(json!([steps[from], {"label":null,"target":{"kind":"localStep","fields":{"step":steps[to]}}}]));
        }
    }
    let graph = json!({"steps":steps,"transitions":transitions,"inheritance":[]});
    let start = if shape >= 16 && function != "acyclicRemainingStepBound" {
        if shape == 20 && matches!(function, "outTransitions" | "nextUnconditionalLocal") {
            format!("{prefix}_missing")
        } else {
            format!("{prefix}_0")
        }
    } else {
        format!("{prefix}_{}", (seed >> 2) % 4)
    };
    match function {
        "isUnconditionalLabel" => {
            json!({"a": match shape % 5 { 0 => None, 1 => Some("always".to_owned()), 2 => Some("true".to_owned()), _ => Some(format!("label{seed}")) }})
        }
        "corridorCandidate" | "terminalCorridor" => json!({"g":graph,"start":start,"fuel":"4"}),
        "acyclicRemainingStepBound" => json!({"g":graph,"_s":start}),
        _ => json!({"g":graph,"s":start}),
    }
}
pub fn boundaries(function: &str) -> Vec<Value> {
    if matches!(
        function,
        "corridorCandidate"
            | "terminalCorridor"
            | "outTransitions"
            | "nextUnconditionalLocal"
            | "acyclicRemainingStepBound"
            | "isUnconditionalLabel"
    ) {
        (0..21).map(|i| args(function, i, i as u8)).collect()
    } else {
        Vec::new()
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if !matches!(
        function,
        "corridorCandidate"
            | "terminalCorridor"
            | "outTransitions"
            | "nextUnconditionalLocal"
            | "acyclicRemainingStepBound"
            | "isUnconditionalLabel"
    ) {
        return None;
    }
    let function = function.to_owned();
    Some(
        (any::<u32>(), 0u8..21)
            .prop_map(move |(seed, shape)| args(&function, seed, shape))
            .boxed(),
    )
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Core.WorkflowGraph",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
