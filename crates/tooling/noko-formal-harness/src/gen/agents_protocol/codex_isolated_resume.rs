//! Synthetic CLI flags and approval choices for Codex adapters.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
const FLAGS: &[&str] = &[
    "config",
    "enable",
    "disable",
    "strictConfig",
    "sandbox",
    "askForApprovalValid",
    "askForApprovalOnFailure",
    "fullAuto",
    "dangerouslyBypass",
    "profile",
    "image",
    "model",
    "cd",
    "ignoreUserConfig",
    "ignoreRules",
    "ephemeral",
    "skipGitRepoCheck",
    "json",
    "color",
];
const APPROVALS: &[&str] = &[
    "approved",
    "declined",
    "cancelled",
    "unknownOption",
    "permissionNone",
];
fn variant(kind: &str) -> Value {
    json!({"kind":kind,"fields":{}})
}
fn flag_strategy() -> BoxedStrategy<Value> {
    prop_oneof![
        proptest::sample::select(FLAGS.to_vec()).prop_map(variant),
        (0u32..100000).prop_map(
            |n| json!({"kind":"unsupported","fields":{"name":format!("--unsupported-{n}")}})
        )
    ]
    .boxed()
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "invalidParamsCode" => vec![json!({})],
        "translateFlag" => FLAGS.iter().map(|f| json!({"x":variant(f)})).collect(),
        "translateSession" => vec![
            json!({"flags":[],"hasResumeId":false}),
            json!({"flags":[variant("ephemeral")],"hasResumeId":true}),
        ],
        "mapApproval" => APPROVALS.iter().map(|x| json!({"x":variant(x)})).collect(),
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "invalidParamsCode" => Some(Just(json!({})).boxed()),
        "translateFlag" => Some(flag_strategy().prop_map(|x| json!({"x":x})).boxed()),
        "translateSession" => Some(
            (
                proptest::collection::vec(flag_strategy(), 0..5),
                any::<bool>(),
            )
                .prop_map(|(flags, resume)| json!({"flags":flags,"hasResumeId":resume}))
                .boxed(),
        ),
        "mapApproval" => Some(
            proptest::sample::select(APPROVALS.to_vec())
                .prop_map(|x| json!({"x":variant(x)}))
                .boxed(),
        ),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    if function == "invalidParamsCode" {
        Some(1)
    } else if function == "mapApproval" {
        Some(APPROVALS.len())
    } else {
        None
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    if function == "invalidParamsCode" || function == "mapApproval" {
        Some(boundaries(function))
    } else {
        None
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Agents.CodexIsolatedResume",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
