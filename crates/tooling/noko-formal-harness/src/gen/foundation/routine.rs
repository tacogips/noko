//! Inputs in the shared Routine oracle and Rust domains.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

const POLICIES: [&str; 4] = ["skip", "queue", "concurrent", "cancelRunning"];

fn settings(p: Option<&str>, q: Option<i64>, c: Option<i64>) -> Value {
    json!({"policy":p,"maxQueuedRuns":q.map(|x|x.to_string()),"maxConcurrentRuns":c.map(|x|x.to_string())})
}
fn resolved(p: &str, q: Option<u32>, c: Option<u32>) -> Value {
    json!({"policy":p,"source":"default","maxQueuedRuns":q.map(|x|x.to_string()),"maxConcurrentRuns":c.map(|x|x.to_string())})
}
fn state(a: u32, q: u32) -> Value {
    json!({"active":a.to_string(),"queued":q.to_string()})
}
fn resolve_boundaries() -> Vec<Value> {
    let mut values = vec![json!({"binding":null,"workflow":null})];
    for p in POLICIES {
        for n in [None, Some(-1), Some(0), Some(1), Some(i64::from(u32::MAX))] {
            values.push(json!({"binding":settings(Some(p),n,None),"workflow":null}));
            values.push(json!({"binding":settings(Some(p),None,n),"workflow":null}));
        }
    }
    // Decode-error cases place the invalid policy in the selected layer.
    for p in ["invalid", ""] {
        values.push(json!({"binding":settings(Some(p),None,None),"workflow":null}));
        values.push(json!({"binding":null,"workflow":settings(Some(p),None,None)}));
    }
    values
}
fn state_boundaries() -> Vec<Value> {
    let mut values = Vec::new();
    for p in POLICIES {
        for a in [0, 1, 2, u32::MAX - 1] {
            for q in [0, 1, 2] {
                values.push(json!({"r":resolved(p,Some(2),Some(2)),"st":state(a,q)}));
            }
        }
    }
    values
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "resolveOverlap" => resolve_boundaries(),
        "admit" | "completeOne" => state_boundaries(),
        "recordRunCompletion" => [None, Some(-1), Some(0), Some(1)]
            .into_iter()
            .flat_map(|old| {
                [-1, 0, 1].into_iter().map(move |at| {
                    json!({"c":{"lastRunAt":old.map(|n:i64|n.to_string()),"runCount":"0"},"atSec":at.to_string()})
                })
            })
            .collect(),
        _ => vec![],
    }
}
fn resolve_strategy() -> BoxedStrategy<Value> {
    (
        0usize..6,
        proptest::option::of(-3i64..10000),
        proptest::option::of(-3i64..10000),
        0u8..4,
        0usize..4,
    )
        .prop_map(|(p, q, c, layer, w)| {
            let policy = [
                "skip",
                "queue",
                "concurrent",
                "cancelRunning",
                "invalid",
                "",
            ][p];
            let binding = settings(Some(policy), q, c);
            let workflow = settings(Some(POLICIES[w]), None, None);
            match layer {
                0 => json!({"binding":binding,"workflow":workflow}),
                1 => json!({"binding":null,"workflow":binding}),
                2 => json!({"binding":binding,"workflow":null}),
                _ => json!({"binding":settings(Some(POLICIES[w]),q,c),"workflow":settings(Some("invalid"),None,None)}),
            }
        })
        .boxed()
}
fn state_strategy() -> BoxedStrategy<Value> {
    (
        0usize..4,
        0u32..10000,
        0u32..10000,
        proptest::option::of(1u32..10000),
        proptest::option::of(1u32..10000),
    )
        .prop_map(
            |(p, a, q, qcap, ccap)| json!({"r":resolved(POLICIES[p],qcap,ccap),"st":state(a,q)}),
        )
        .boxed()
}
fn completion_strategy() -> BoxedStrategy<Value> {
    (proptest::option::of(-2_000_000_000i64..2_000_000_000), -2_000_000_000i64..2_000_000_000, 0u64..1_000_000)
        .prop_map(|(old, at, count)| {
            json!({"c":{"lastRunAt":old.map(|n|n.to_string()),"runCount":count.to_string()},"atSec":at.to_string()})
        })
        .boxed()
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "resolveOverlap" => Some(resolve_strategy()),
        "admit" | "completeOne" => Some(state_strategy()),
        "recordRunCompletion" => Some(completion_strategy()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(_function: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_function: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Foundation.Routine",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
