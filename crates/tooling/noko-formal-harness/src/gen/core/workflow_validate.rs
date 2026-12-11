//! Inputs for the public stall-policy resolver, restricted to Rust's u32 caps.
use proptest::prelude::*;
use serde_json::{Value, json};

fn partial(n: u32, mask: u8) -> Value {
    let num =
        |bit: u8, offset: u32| (mask & bit != 0).then(|| n.saturating_add(offset).to_string());
    json!({"enabled": (mask & 1 != 0).then_some(n.is_multiple_of(2)),
        "checkIntervalSeconds": num(2, 0), "stallThresholdSeconds": num(4, 1),
        "nudgeGraceSeconds": num(8, 2), "maxNudges": num(16, 0),
        "maxHandoverRestarts": num(32, 1)})
}
fn resolved(n: u32) -> Value {
    json!({"enabled":n.is_multiple_of(2), "checkIntervalSeconds":n.to_string(),
        "stallThresholdSeconds":n.to_string(), "nudgeGraceSeconds":n.to_string(),
        "maxNudges":n.to_string(), "maxHandoverRestarts":n.to_string()})
}
fn resolved_default() -> Value {
    json!({"enabled":false,"checkIntervalSeconds":"30","stallThresholdSeconds":"180","nudgeGraceSeconds":"90","maxNudges":"2","maxHandoverRestarts":"2"})
}
fn argument(function: &str, n: u32, mask: u8) -> Value {
    match function {
        "builtInDefaults" => json!({}),
        "overlay" => json!({"p": partial(n, mask), "base": resolved(n / 2)}),
        "resolveStallPolicy" => {
            json!({"runReq":partial(n,mask), "step":partial(n/2,mask.rotate_left(1)),
            "node":partial(n/3,mask.rotate_left(2)), "defaults":partial(n/4,mask.rotate_left(3))})
        }
        "targetExists" | "transitionValid" | "stepValid" | "validateWorkflow" => {
            let count = 2 + (n as usize % 3);
            let mut ids: Vec<String> = (0..count).map(|i| format!("s{n}_{i}")).collect();
            if function == "validateWorkflow" && mask & 1 != 0 {
                ids[count - 1] = ids[0].clone();
            }
            let choose = |choice: u8| match choice % 3 {
                0 => Value::Null,
                1 => json!(ids[1]),
                _ => json!("missing"),
            };
            let t = json!({"toStepId":choose(mask / 2), "resumeStepId":choose(mask / 6), "joinStepId":choose(mask / 18)});
            let (check, threshold, grace) = match (n / 3) % 7 {
                0 => (5, 5, 1),
                1 => (4, 5, 1),
                2 => (5, 4, 1),
                3 => (5, 5, 0),
                4 => (6, 5, 1),
                5 => (5, 6, 1),
                _ => (30, 180, 90),
            };
            let stall = json!({"enabled":false,"checkIntervalSeconds":check.to_string(),"stallThresholdSeconds":threshold.to_string(),"nudgeGraceSeconds":grace.to_string(),"maxNudges":"2","maxHandoverRestarts":"2"});
            let step = |id: &str, active: bool| json!({"stepId":id,"nodeKind":"agent","hasSandbox":false,"hasContainer":false,"hasRemotePlacement":false,"pluginAuth":"builtinCatalog", "resolvedStall":if active { stall.clone() } else { resolved_default() }, "transitions": if active { vec![t.clone()] } else { vec![] }});
            match function {
                "targetExists" => json!({"ids":ids,"target":choose(mask)}),
                "transitionValid" => json!({"ids":ids,"t":t}),
                "stepValid" => json!({"ids":ids,"s":step(&ids[0], true)}),
                _ => {
                    json!({"wf":{"entryStepId": if mask & 2 == 0 { ids[0].as_str() } else { "missing" },"steps":ids.iter().enumerate().map(|(i, id)| step(id, i == 0)).collect::<Vec<_>>()}})
                }
            }
        }
        _ => Value::Null,
    }
}
pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "builtInDefaults" {
        return vec![json!({})];
    }
    if ![
        "overlay",
        "resolveStallPolicy",
        "targetExists",
        "transitionValid",
        "stepValid",
        "validateWorkflow",
    ]
    .contains(&function)
    {
        return vec![];
    }
    [0, 1, 4, 5, 30, 180, u32::MAX]
        .into_iter()
        .flat_map(|n| {
            [0, 1, 31, 63]
                .into_iter()
                .map(move |m| argument(function, n, m))
        })
        .collect()
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "builtInDefaults" {
        return Some(Just(json!({})).boxed());
    }
    if ![
        "overlay",
        "resolveStallPolicy",
        "targetExists",
        "transitionValid",
        "stepValid",
        "validateWorkflow",
    ]
    .contains(&function)
    {
        return None;
    }
    let name = function.to_owned();
    Some(
        (any::<u32>(), any::<u8>())
            .prop_map(move |(n, m)| argument(&name, n, m))
            .boxed(),
    )
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "builtInDefaults").then_some(1)
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    (function == "builtInDefaults").then(|| vec![json!({})])
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Core.WorkflowValidate",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
