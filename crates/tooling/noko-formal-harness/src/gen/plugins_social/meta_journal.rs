//! Exhaustive transition cases for the Meta journal.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn domain(function: &str) -> Option<Vec<Value>> {
    if function == "casHead" {
        return Some(
            ["empty", "fresh", "match", "stale"]
                .into_iter()
                .map(|case| json!({"case": case}))
                .collect(),
        );
    }
    if function == "recoverPending" {
        return Some(
            ["old", "new", "forged"]
                .into_iter()
                .map(|case| json!({"case": case}))
                .collect(),
        );
    }
    if function == "rotationCheckpoint" {
        return Some(
            ["before", "retired", "complete"]
                .into_iter()
                .map(|phase| json!({"phase":phase}))
                .collect(),
        );
    }
    if function == "durableReplay" {
        let cases = domain("transition")?;
        let events: Vec<Value> = cases.into_iter().map(|v| v["event"].clone()).collect();
        return Some(vec![
            json!({"events": []}),
            json!({"events": events[..4].to_vec()}),
            json!({"events": [events[0].clone(), events[1].clone(), events[0].clone()]}),
            json!({"events": [events[0].clone(), events[3].clone(), events[4].clone()]}),
            json!({"events": [events[0].clone(), events[3].clone(), events[5].clone(), events[0].clone()]}),
            json!({"events": [events[0].clone(), events[3].clone(), events[6].clone()]}),
            json!({"events": [events[0].clone(), events[3].clone(), events[7].clone()]}),
        ]);
    }
    if function != "transition" {
        return None;
    }
    let mut inputs = Vec::new();
    for state in [
        "prepared",
        "inFlight",
        "succeeded",
        "outcomeUnknown",
        "failedSafeToRetry",
    ] {
        let mut events: Vec<Value> = ["beginSend", "http2xx", "http4xxSafe", "ambiguousOr3xx"]
            .into_iter()
            .map(|kind| json!({"kind":kind,"fields":{}}))
            .collect();
        events.extend(
            [
                "verifiedEffect",
                "verifiedNoEffect",
                "pending",
                "unavailable",
            ]
            .into_iter()
            .map(|v| json!({"kind":"reconcile","fields":{"v":{"kind":v,"fields":{}}}})),
        );
        for event in events {
            inputs.push(json!({"state":{"kind":state,"fields":{}},"event":event}));
        }
    }
    Some(inputs)
}
pub fn boundaries(function: &str) -> Vec<Value> {
    domain(function).unwrap_or_default()
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "durableReplay" {
        let events: Vec<Value> = domain("transition")?
            .into_iter()
            .take(8)
            .map(|v| v["event"].clone())
            .collect();
        return Some(
            proptest::collection::vec(proptest::sample::select(events), 0..12)
                .prop_map(|events| json!({"events":events}))
                .boxed(),
        );
    }
    domain(function).map(|v| proptest::sample::select(v).boxed())
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    if function == "transition"
        || function == "rotationCheckpoint"
        || function == "casHead"
        || function == "recoverPending"
    {
        domain(function).map(|v| v.len())
    } else {
        None
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    if function == "transition"
        || function == "rotationCheckpoint"
        || function == "casHead"
        || function == "recoverPending"
    {
        domain(function)
    } else {
        None
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Social.MetaJournal",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
