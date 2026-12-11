//! Apple policy input generators, constrained to Rust machine integers.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn tag(k: &str) -> Value {
    json!({"kind":k,"fields":{}})
}
fn finite(f: &str) -> Option<Vec<Value>> {
    match f {
        "evaluatePlatformGate" => Some(
            ["macos", "linux", "other"]
                .iter()
                .flat_map(|os| {
                    [
                        "eventKit",
                        "notifications",
                        "accessibility",
                        "phoneAudio",
                        "liveNotesMail",
                        "pureSchemaValidation",
                    ]
                    .iter()
                    .map(move |cap| json!({"os":tag(os),"cap":tag(cap)}))
                })
                .collect(),
        ),
        "authorizeAppleOp" => Some(
            ["full", "reader"]
                .iter()
                .flat_map(|role| {
                    ["query", "mutation", "hiddenPhoneAudio"]
                        .iter()
                        .map(move |op| json!({"role":tag(role),"op":tag(op)}))
                })
                .collect(),
        ),
        _ => None,
    }
}
pub fn boundaries(f: &str) -> Vec<Value> {
    if let Some(v) = finite(f) {
        return v;
    }
    match f {
        "isAppleWorkflowId" | "resolveWorkflowPluginId" => {
            ["", "other", "noko/apple-", "riela/apple-gateway-"]
                .iter()
                .map(|s| json!({"id":s}))
                .collect()
        }
        "validateWorkflowPluginManifest" => {
            vec![json!({"pluginId":"apple"}), json!({"pluginId":"other"})]
        }
        "appleRetryDelay" => [0, 1, 5, 6, u32::MAX]
            .iter()
            .flat_map(|a| {
                [0, 1, 59, 60, u64::MAX]
                    .iter()
                    .map(move |i| json!({"attempt":a.to_string(),"initial":i.to_string()}))
            })
            .collect(),
        "decideAppleWriteRetry" => [false, true]
            .into_iter()
            .flat_map(|deadline| {
                [(0u32, 0u32), (1, 1), (0, 1), (6, 7), (7, 7)]
                    .into_iter()
                    .map(move |(retries, max)| json!({"f":{"definitelyNotDispatched":true,"transient":true},"st":{"retries":retries.to_string(),"maxRetries":max.to_string(),"deadlineExceeded":deadline}}))
            })
            .collect(),
        _ => vec![],
    }
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    if let Some(v) = finite(f) {
        return Some(proptest::sample::select(v).boxed());
    }
    match f {
"isAppleWorkflowId"|"resolveWorkflowPluginId"=>Some(("[a-z]{0,12}",0u8..3).prop_map(|(s,n)|json!({"id":format!("{}{}",["","noko/apple-","riela/apple-gateway-"][n as usize],s)})).boxed()),
"validateWorkflowPluginManifest"=>Some(prop_oneof![Just("apple".to_string()),"[a-z]{0,12}"].prop_map(|s|json!({"pluginId":s})).boxed()),
"appleRetryDelay"=>Some((prop_oneof![8 => 0u64..=60, 1 => any::<u64>()],any::<u32>()).prop_map(|(i,a)|json!({"initial":i.to_string(),"attempt":a.to_string()})).boxed()),
"decideAppleWriteRetry"=>Some((any::<bool>(),any::<bool>(),0u32..8,0u32..8,any::<bool>()).prop_map(|(d,t,r,m,e)|json!({"f":{"definitelyNotDispatched":d,"transient":t},"st":{"retries":r.to_string(),"maxRetries":m.to_string(),"deadlineExceeded":e}})).boxed()),_=>None}
}
pub fn exhaustive_domain_size(f: &str) -> Option<usize> {
    finite(f).map(|v| v.len())
}
pub fn exhaustive_domain(f: &str) -> Option<Vec<Value>> {
    finite(f)
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.SocialWebApple.ApplePlatformGate",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
