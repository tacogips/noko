//! Constrained machine-representable retry inputs.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn argument(function: &str, n: u64, m: u64) -> Value {
    let p = json!({"maxAttempts": (n % 10).to_string(), "baseMs": (n % 10000).to_string(), "maxDelayMs": if m.is_multiple_of(2) { Some((m % 10000).to_string()) } else { None }, "maxElapsedMs": if m.is_multiple_of(3) { Some((m % 10000).to_string()) } else { None }, "maxExponent": (m % 64).to_string()});
    let j = match m % 3 {
        0 => json!({"kind":"none"}),
        1 => json!({"kind":"deterministic","fractionBps":(m % 20000).to_string()}),
        _ => json!({"kind":"uniform","factorBps":(m % 20000).to_string()}),
    };
    match function {
        "maxDurationMs" => json!({}),
        "run" | "runLoop" => {
            let max_attempts = 1 + n % 8;
            let p = json!({"maxAttempts":max_attempts.to_string(),"baseMs":(m%100).to_string(),"maxDelayMs":null,"maxElapsedMs":if m.is_multiple_of(4) { Some((m % 100).to_string()) } else { None },"maxExponent":(n % 8).to_string()});
            let step = |success: bool, index: u64| json!({"succeeded":success,"verdict":{"retryable":!m.wrapping_add(index).is_multiple_of(5),"retryAfterMs":if m.is_multiple_of(3) { Some((n % 100).to_string()) } else { None }},"elapsedAfterMs":((n % 100) + index).to_string(),"canceledBeforeSleep":m.is_multiple_of(7)});
            let script = json!({"steps":(0..(n%5)).map(|i| step(false, i)).collect::<Vec<_>>(),"default":step(true, 0)});
            if function == "run" {
                json!({"p":p,"j":j,"script":script,"idempotent":m.is_multiple_of(2),"preCanceled":n.is_multiple_of(11)})
            } else {
                json!({"p":p,"j":j,"script":script,"idempotent":m.is_multiple_of(2),"fuel":(max_attempts + m % 3).to_string(),"attempt":"0"})
            }
        }
        "satAdd" => json!({"a":n.to_string(),"b":m.to_string()}),
        "satMulPow2" => json!({"a":n.to_string(),"b":(m % 128).to_string()}),
        "capDelay" => {
            json!({"maxDelay": if m.is_multiple_of(2) {Some(m.to_string())} else {None},"d":n.to_string()})
        }
        "attempts" => json!({"p":p}),
        "retryAfterDelay" => json!({"p":p,"ra":n.to_string()}),
        "backoff" => json!({"p":p,"j":j,"attempt":(n % 128).to_string()}),
        "next" => {
            json!({"p":p,"j":j,"attempt":(n % 12).to_string(),"idempotent":m.is_multiple_of(2),"verdict":{"retryable":!m.is_multiple_of(3),"retryAfterMs":if m.is_multiple_of(5) {Some((m % 10000).to_string())} else {None}},"elapsedMs":(m % 10000).to_string()})
        }
        _ => Value::Null,
    }
}
pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "maxDurationMs" {
        return vec![json!({})];
    }
    if ![
        "run",
        "runLoop",
        "satAdd",
        "satMulPow2",
        "capDelay",
        "attempts",
        "retryAfterDelay",
        "backoff",
        "next",
    ]
    .contains(&function)
    {
        return vec![];
    }
    [0, 1, 62, 63, 1 << 62, u64::MAX]
        .into_iter()
        .flat_map(|n| {
            [0, 1, 63, u64::MAX]
                .into_iter()
                .map(move |m| argument(function, n, m))
        })
        .collect()
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "maxDurationMs" {
        return Some(Just(json!({})).boxed());
    }
    if ![
        "run",
        "runLoop",
        "satAdd",
        "satMulPow2",
        "capDelay",
        "attempts",
        "retryAfterDelay",
        "backoff",
        "next",
    ]
    .contains(&function)
    {
        return None;
    }
    let name = function.to_owned();
    Some(
        (any::<u64>(), any::<u64>())
            .prop_map(move |(n, m)| argument(&name, n, m))
            .boxed(),
    )
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "maxDurationMs").then_some(1)
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    (function == "maxDurationMs").then(|| vec![json!({})])
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Foundation.Retry",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
