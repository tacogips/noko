//! Complete finite domain for the write retry decision.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    if function != "decide" {
        return Vec::new();
    }
    ["beforeSend", "sending", "response"]
        .into_iter()
        .flat_map(|stage| {
            [false, true].into_iter().flat_map(move |written| {
                [false, true].into_iter().map(move |safe| {
                    json!({"stage": {"kind": stage, "fields": {}}, "bytesWritten": written, "safeMethod": safe})
                })
            })
        })
        .collect()
}

pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "decide" => Some(
            (prop::sample::select(vec!["beforeSend", "sending", "response"]), any::<bool>(), any::<bool>())
                .prop_map(|(stage, written, safe)| json!({"stage": {"kind": stage, "fields": {}}, "bytesWritten": written, "safeMethod": safe}))
                .boxed(),
        ),
        _ => None,
    }
}

pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "decide").then_some(12)
}

pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    (function == "decide").then(|| boundaries(function))
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Common.WriteRetry",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
