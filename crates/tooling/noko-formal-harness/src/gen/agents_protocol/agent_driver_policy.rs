//! Input domains for the agent driver policy adapters.
use proptest::prelude::*;
use serde_json::{Value, json};
const VENDORS: &[&str] = &[
    "claudeCode",
    "codex",
    "cursor",
    "cursorAcp",
    "kiroAcp",
    "openCodeAcp",
    "museAcp",
    "piRpc",
    "antigravity",
    "cursorApi",
    "openai",
    "anthropic",
    "gemini",
    "openrouter",
];
fn v(kind: &str) -> Value {
    json!({"kind":kind,"fields":{}})
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    match function {
        "isCLI" | "supportsMCP" | "supportsModels" | "supportsUsage" | "supportsTranscription" => {
            Some(
                VENDORS
                    .iter()
                    .map(|x| {
                        if function == "supportsModels" {
                            json!({"v":v(x)})
                        } else {
                            json!({"x":v(x)})
                        }
                    })
                    .collect(),
            )
        }
        "supportsPreset" => Some(
            VENDORS
                .iter()
                .flat_map(|x| ["noTools", "webSearch"].map(move |p| json!({"x":v(x),"x_1":v(p)})))
                .collect(),
        ),
        "classifyReadiness" => Some(VENDORS.iter().flat_map(|vendor| [false,true].into_iter().flat_map(move |version| [false,true].into_iter().map(move |available| json!({"f":{"vendor":v(vendor),"versionSupported":version,"available":available}})))).collect()),
        "parseCliClientFlags" => Some((0..16).map(|n| json!({"f":{"hasAgent":n & 1 != 0,"hasPermissions":n & 2 != 0,"hasPermissionPolicy":n & 4 != 0,"permissionsBeforeAgent":n & 8 != 0}})).collect()),
        "reservedRuntimeEnvVars" => Some(vec![json!({})]),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|v| v.len())
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "checkTemplate" => template_cases(),
        "openSessionWithEnv" => vec![
            json!({"x":v("missing")}),
            json!({"x":{"kind":"provided","fields":{"vars":[]}}}),
            json!({"x":{"kind":"provided","fields":{"vars":[["KEY","value"],["OTHER","two"]]}}}),
        ],
        _ => exhaustive_domain(function).unwrap_or_default(),
    }
}

// Representative texts cover all flag combinations, plus both ways to exceed
// the input limit. The underlying strings are unbounded, so this is not an
// exhaustive domain.
fn template_cases() -> Vec<Value> {
    let mut cases = Vec::new();
    for has in [false, true] {
        for binding in ["missing", "nullVal", "present"] {
            for shadow in [false, true] {
                for bad in [false, true] {
                    for newline in [false, true] {
                        for dash in [false, true] {
                            if !has && (shadow || newline || dash) {
                                continue;
                            }
                            let mut text = String::new();
                            if dash {
                                text.push('-');
                            }
                            text.push_str("safe");
                            if bad {
                                text.push('\0');
                            }
                            if newline {
                                text.push('\n');
                            }
                            let b = if binding == "present" {
                                json!({"kind":"present","fields":{"val":text}})
                            } else {
                                v(binding)
                            };
                            cases.push(json!({"i":{"hasTemplateRef":has,"trustedBinding":b,"shadowedByUpstream":shadow,"hasNulOrOversize":bad,"injectsNewline":newline,"startsWithTemplateAndDash":dash}}));
                        }
                    }
                }
            }
        }
    }
    for size in [65536, 65537] {
        cases.push(json!({"i":{"hasTemplateRef":true,"trustedBinding":{"kind":"present","fields":{"val":"x".repeat(size)}},"shadowedByUpstream":false,"hasNulOrOversize":size > 65536,"injectsNewline":false,"startsWithTemplateAndDash":false}}));
    }
    cases
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if let Some(values) = exhaustive_domain(function) {
        return Some(proptest::sample::select(values).boxed());
    }
    match function {
        "checkTemplate" => {
            let cases = template_cases().into_iter().filter(|case| {
                case["i"]["trustedBinding"]["kind"] == "present"
                    && case["i"]["trustedBinding"]["fields"]["val"]
                        .as_str().is_some_and(|text| text.len() < 100)
            }).collect::<Vec<_>>();
            Some((proptest::sample::select(cases), any::<u32>()).prop_map(|(mut case, suffix)| {
                let text = case["i"]["trustedBinding"]["fields"]["val"].as_str().unwrap_or_default();
                case["i"]["trustedBinding"]["fields"]["val"] = json!(format!("{text}{suffix}"));
                case
            }).boxed())
        },
        "openSessionWithEnv" => Some(prop_oneof![Just(json!({"x":v("missing")})), proptest::collection::vec(("[A-Z]{1,8}", "[a-z]{0,12}"), 0..5).prop_map(|vars| json!({"x":{"kind":"provided","fields":{"vars":vars}}}))].boxed()),
        "validateProvider" => Some(proptest::prop_oneof![proptest::sample::select(noko_ai_agents::env::RESERVED_RUNTIME_ENV_VARS.to_vec()).prop_map(str::to_owned), "[A-Z_][A-Z0-9_]{0,24}"].prop_map(|key|json!({"apiKeyEnv":key})).boxed()),
        "classifyTranscriptionFailure" => Some((any::<bool>(),any::<bool>(),any::<bool>(),prop_oneof![Just(0u16),Just(399),Just(400),Just(401),Just(403),Just(429),Just(499),Just(500),Just(599),Just(600),any::<u16>()]).prop_map(|(t,q,r,s)|json!({"i":{"transportError":t,"vendorQuota":q,"vendorRateLimit":r,"httpStatus":s.to_string()}})).boxed()),
        "selectPermissionOption" => Some((proptest::sample::select(vec!["cancel","allow","reject"]), proptest::collection::vec((proptest::sample::select(vec!["allowOnce","allowAlways","rejectOnce","rejectAlways","other"]),"[a-z]{0,8}"),0..6)).prop_map(|(p,options)|json!({"policy":v(p),"offered":options.into_iter().map(|(k,id)|json!({"id":id,"kind":if k == "other" { json!({"kind":"other","fields":{"s":"other"}}) } else { v(k) }})).collect::<Vec<_>>() })).boxed()),
        _ => None,
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Agents.AgentDriverPolicy",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
