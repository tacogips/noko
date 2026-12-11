//! Constrained inputs for nested fanout classification and settlement.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

const STATUSES: [&str; 8] = [
    "created",
    "running",
    "suspended",
    "completed",
    "failedMaxSteps",
    "failedOther",
    "cancelled",
    "skipped",
];
fn variant(kind: &str) -> Value {
    json!({"kind":kind,"fields":{}})
}
fn outcome(index: usize, status: &str) -> Value {
    json!({"index":index.to_string(),"status":variant(status)})
}
fn finite(function: &str) -> Option<Vec<Value>> {
    match function {
        "classifyFanoutBranchState" => {
            Some(STATUSES.iter().map(|s| json!({"_a":variant(s)})).collect())
        }
        "isCompleted" | "isFailure" | "isPending" => Some(
            STATUSES
                .iter()
                .map(|s| json!({"outcome":outcome(0,s)}))
                .collect(),
        ),
        "advancePhase" => Some(
            ["prepared", "childTerminal", "delivered", "recoveryRequired"]
                .iter()
                .flat_map(|cur| {
                    ["prepared", "childTerminal", "delivered", "recoveryRequired"]
                        .iter()
                        .map(move |next| json!({"cur":variant(cur),"next":variant(next)}))
                })
                .collect(),
        ),
        "canRunChildEffect" => Some(
            ["prepared", "childTerminal", "delivered", "recoveryRequired"]
                .iter()
                .map(|p| json!({"phase":variant(p)}))
                .collect(),
        ),
        "receiptFailure" => Some(
            std::iter::once(json!({"receipt":null}))
                .chain(
                    ["completed", "failed", "cancelled", "skipped"]
                        .iter()
                        .map(|s| json!({"receipt":variant(s)})),
                )
                .collect(),
        ),
        _ => None,
    }
}
pub fn boundaries(function: &str) -> Vec<Value> {
    if let Some(domain) = finite(function) {
        return domain;
    }
    if function == "effectiveBudget" {
        return [0u64, 1, 3, u64::MAX]
            .into_iter()
            .flat_map(|max| {
                [0u64, 1, 2, u64::MAX]
                    .into_iter()
                    .map(move |epoch| json!({"max": max.to_string(), "epoch": epoch.to_string()}))
            })
            .collect();
    }
    if matches!(function, "settle" | "settleExternal") {
        return ["failFast", "collectAll", "collectPartial"]
            .iter()
            .flat_map(|p| {
                [
                    vec![],
                    vec![outcome(0, "completed")],
                    vec![outcome(0, "failedOther")],
                    vec![outcome(0, "suspended")],
                ]
                .into_iter()
                .map(move |xs| json!({"policy":variant(p),"outcomes":xs}))
            })
            .collect();
    }
    vec![]
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if let Some(domain) = finite(function) {
        return Some(proptest::sample::select(domain).boxed());
    }
    if function == "effectiveBudget" {
        return Some(
            (any::<u64>(), any::<u64>())
                .prop_map(|(max, epoch)| json!({"max":max.to_string(),"epoch":epoch.to_string()}))
                .boxed(),
        );
    }
    if matches!(function, "settle" | "settleExternal") {
        return Some((0usize..3, proptest::collection::vec(0usize..8, 0..8)).prop_map(|(p, statuses)| {
            let policies = ["failFast", "collectAll", "collectPartial"];
            json!({"policy":variant(policies[p]),"outcomes":statuses.iter().enumerate().map(|(i,s)| outcome(i, STATUSES[*s])).collect::<Vec<_>>()})
        }).boxed());
    }
    if function == "deliverParent" {
        return Some((any::<u64>(), any::<bool>()).prop_map(|(digest, delivered)| json!({"rec":{"digest":digest.to_string(),"phase":variant("prepared"),"parentDelivered":delivered}})).boxed());
    }
    if function == "itemBranches" {
        return Some(
            proptest::collection::vec(any::<u64>(), 0..=256)
                .prop_map(
                    |items| json!({"items":items.iter().map(u64::to_string).collect::<Vec<_>>()}),
                )
                .boxed(),
        );
    }
    if function == "reserve" {
        return Some((any::<u64>(), any::<bool>(), any::<bool>(), 0usize..4, any::<bool>()).prop_map(|(digest, exists, equal, phase, delivered)| {
            let existing = if exists { json!({"digest":if equal { digest } else { digest.wrapping_add(1) }.to_string(), "phase":variant(["prepared", "childTerminal", "delivered", "recoveryRequired"][phase]), "parentDelivered":delivered}) } else { Value::Null };
            json!({"existing":existing,"incomingDigest":digest.to_string()})
        }).boxed());
    }
    if function == "inputOrderedOutcomes" {
        return Some(
            (any::<u64>(), 0usize..12)
                .prop_map(|(bits, len)| {
                    let input = (0..len)
                        .map(|i| outcome(i, "completed"))
                        .collect::<Vec<_>>();
                    let completion = (0..len)
                        .rev()
                        .filter(|i| (bits >> i) & 1 != 0)
                        .map(|i| input[i].clone())
                        .collect::<Vec<_>>();
                    json!({"input":input,"completionOrder":completion})
                })
                .boxed(),
        );
    }
    if matches!(function, "dependencyWave" | "ready" | "blocked") {
        let name = function.to_owned();
        return Some((any::<u64>(), any::<u64>()).prop_map(move |(edges, state)| {
            let graph = (0..6).map(|i| json!({"id":i.to_string(),"deps":(0..i).filter(|j| (edges >> (i * 6 + j)) & 1 != 0).map(|j| j.to_string()).collect::<Vec<_>>()})).collect::<Vec<_>>();
            let statuses = ["completed", "failed", "cancelled", "skipped"];
            let receipts = (0..6).filter_map(|i| { let n = (state >> (i * 3)) & 7; (n < 4).then(|| json!({"id":i.to_string(),"status":variant(statuses[n as usize])})) }).collect::<Vec<_>>();
            if name == "dependencyWave" {
                let completed = (0..6).filter(|i| (state >> i) & 1 != 0).map(|i| i.to_string()).collect::<Vec<_>>();
                json!({"branches":(0..6).map(|i| i.to_string()).collect::<Vec<_>>(),"completed":completed,"dependencies":graph})
            } else if name == "ready" { json!({"graph":graph,"receipts":receipts}) }
            else { json!({"policy":variant(["failFast","collectAll","collectPartial"][(state as usize >> 24)%3]),"graph":graph,"receipts":receipts}) }
        }).boxed());
    }
    None
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    finite(function).map(|v| v.len())
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    finite(function)
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Core.NestedFanout",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
