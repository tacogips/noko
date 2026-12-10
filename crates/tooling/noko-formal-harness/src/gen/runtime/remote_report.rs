//! Owner-loss reconciliation fixtures.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn owner_case(n: u64) -> Value {
    let fence = n % 100 + 1;
    let binding = json!({"task":"task", "attempt":"attempt", "session":"session", "host":"host", "request":"request", "fence":fence.to_string()});
    let mut expected = binding.clone();
    match (n >> 5) % 7 {
        1 => expected["task"] = json!("wrong"),
        2 => expected["attempt"] = json!("wrong"),
        3 => expected["session"] = json!("wrong"),
        4 => expected["host"] = json!("wrong"),
        5 => expected["request"] = json!("wrong"),
        6 => expected["fence"] = json!((fence + 1).to_string()),
        _ => {}
    }
    json!({"pending":{"binding":binding, "expiresAt":"150", "immediateHandoverPending":n & 2 == 0}, "expected":expected, "now": if n & 4 == 0 {"200"} else {"150"}, "authorized":n & 8 == 0, "durableCommit":n & 16 == 0})
}
fn case(function: &str, n: u64) -> Value {
    if function == "reconcileExpiredOwner" {
        return owner_case(n);
    }
    let fence = (n % 100 + 1).to_string();
    let lease = json!({"digest":"credential", "fence":fence, "expiresAt":"150"});
    let stored = n & 1 != 0;
    let state = json!({"liveLease": if stored {Value::Null} else {lease.clone()}, "receipt": if stored {json!({"lease":lease, "payload":"prior"})} else {Value::Null}, "reconciliationWrites": if stored {"1"} else {"0"}});
    json!({"state":state, "report":{"digest": if n & 2 == 0 {"credential"} else {"other"}, "fence":if n & 32 == 0 {fence.clone()} else {(n % 100 + 2).to_string()}, "payload":if n & 4 == 0 {"prior"} else {"other"}, "now":if n & 8 == 0 {"100"} else {"150"}}, "validDisposition":n & 16 == 0})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    if matches!(function, "reconcileExpiredOwner" | "reconcile") {
        (0..32).map(|n| case(function, n)).collect()
    } else {
        vec![]
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if matches!(function, "reconcileExpiredOwner" | "reconcile") {
        let function = function.to_owned();
        Some(any::<u64>().prop_map(move |n| case(&function, n)).boxed())
    } else {
        None
    }
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Runtime.RemoteReport",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
