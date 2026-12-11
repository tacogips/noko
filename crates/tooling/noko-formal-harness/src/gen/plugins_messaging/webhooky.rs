//! Boundary and seeded WebSocket frame cases.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "dedupeKey" => [("", i64::MIN, ""), ("src:other", -1, "{}"), ("src", 1, "2.{}"), ("src", 12, "{}.0"), ("src", i64::MAX, "-0.0"), ("src", 0, "0")].into_iter().map(|(source, timestamp, canonical)| json!({"source":source, "timestamp":timestamp.to_string(), "canonical":canonical})).collect(),
        "cliDedupeMatchesCore" => [r#"{"z":0,"a":1}"#, r#"{"x":2,"x":1}"#, r#"{"nested":{"z":[{"b":2,"a":1}],"a":-0.0},"nested":{"a":0}}"#, "-0.0", "0"].into_iter().map(|raw| json!({"source":"src", "timestamp":"0", "raw":raw})).collect(),
        "isTerminal" => ["streamClosedByServer", "transport", "invalidConfig", "frameTooLarge"].into_iter().map(|kind| json!({"kind":kind})).collect(),
        "readFrameAllowed" => [0u64, 125, 126, 65535, 65536, 8388608, 8388609].into_iter().flat_map(|length| [0u8, 8].into_iter().flat_map(move |opcode| [false, true].into_iter().map(move |fin| json!({"length":length.to_string(),"fin":fin,"opcode":opcode.to_string()})))).collect(),
        "writeFrameAllowed" => [0u64, 1, 125, 126, 8388608].into_iter().map(|length| json!({"length":length.to_string()})).collect(),
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "dedupeKey" => Some(("[a-z]{0,8}", any::<i64>(), "[a-z0-9.]{0,20}").prop_map(|(source,timestamp,canonical)| json!({"source":source,"timestamp":timestamp.to_string(),"canonical":canonical})).boxed()),
        "cliDedupeMatchesCore" => Some(("[a-z]{0,8}", any::<i64>(), any::<u32>()).prop_map(|(source,timestamp,value)| json!({"source":source,"timestamp":timestamp.to_string(),"raw":format!("{{\"x\":{value}}}")})).boxed()),
        "isTerminal" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "readFrameAllowed" => Some((0u16..512, any::<bool>(), 0u8..16).prop_map(|(length,fin,opcode)| json!({"length":length.to_string(),"fin":fin,"opcode":opcode.to_string()})).boxed()),
        "writeFrameAllowed" => Some((0u16..512).prop_map(|length| json!({"length":length.to_string()})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "isTerminal").then_some(4)
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Messaging.Webhooky",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
