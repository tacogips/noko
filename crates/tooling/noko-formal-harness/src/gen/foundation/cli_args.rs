//! Inputs for CLI token classification and scanner operations.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn arg() -> BoxedStrategy<String> {
    prop_oneof![
        Just("".into()),
        Just("--".into()),
        Just("-".into()),
        Just("--help".into()),
        Just("-h".into()),
        "[-=a-zA-Z0-9]{0,16}"
    ]
    .boxed()
}
fn tokens() -> BoxedStrategy<Value> {
    (0u8..5, arg(), arg())
        .prop_map(|(k, a, b)| match k {
            0 => json!({"kind":"longFlag","fields":{"name":a}}),
            1 => json!({"kind":"shortFlag","fields":{"name":a}}),
            2 => json!({"kind":"attachedValue","fields":{"flag":a,"value":b}}),
            3 => json!({"kind":"terminator","fields":{}}),
            _ => json!({"kind":"positional","fields":{"value":a}}),
        })
        .boxed()
}
pub fn boundaries(f: &str) -> Vec<Value> {
    match f {
        "classifyArg" => ["", "-", "--", "--help", "-h", "--a=b=c", "---"]
            .iter()
            .map(|a| json!({"arg":a}))
            .collect(),
        "isHelpToken" => vec![
            json!({"token":{"kind":"terminator","fields":{}}}),
            json!({"token":{"kind":"longFlag","fields":{"name":"help"}}}),
            json!({"token":{"kind":"shortFlag","fields":{"name":"h"}}}),
        ],
        "scanAll" => vec![json!({"args":[]}), json!({"args":["--","-h"]})],
        "nextToken" => vec![
            json!({"st":{"args":[],"afterTerminator":false}}),
            json!({"st":{"args":["--","-h"],"afterTerminator":false}}),
            json!({"st":{"args":["--"],"afterTerminator":true}}),
        ],
        "consumeValue" => vec![
            json!({"st":{"args":[],"afterTerminator":false},"rejectLeadingDash":true}),
            json!({"st":{"args":["-x"],"afterTerminator":true},"rejectLeadingDash":true}),
        ],
        "validateRemoteSelector" => vec![
            json!({"remote":null,"allRemotes":false}),
            json!({"remote":"","allRemotes":false}),
            json!({"remote":"*","allRemotes":false}),
            json!({"remote":"prod","allRemotes":true}),
        ],
        _ => vec![],
    }
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f {
    "classifyArg" => Some(arg().prop_map(|arg|json!({"arg":arg})).boxed()),
    "isHelpToken" => Some(tokens().prop_map(|token|json!({"token":token})).boxed()),
    "scanAll" => Some(prop::collection::vec(arg(),0..8).prop_map(|args|json!({"args":args})).boxed()),
    "nextToken" => Some((prop::collection::vec(arg(),0..8),any::<bool>()).prop_map(|(args,after)|json!({"st":{"args":args,"afterTerminator":after}})).boxed()),
    "consumeValue" => Some((prop::collection::vec(arg(),0..8),any::<bool>(),any::<bool>()).prop_map(|(args,after,reject)|json!({"st":{"args":args,"afterTerminator":after},"rejectLeadingDash":reject})).boxed()),
    "validateRemoteSelector" => Some((prop::option::of(prop_oneof![arg(),Just("*".into())]),any::<bool>()).prop_map(|(remote,all)|json!({"remote":remote,"allRemotes":all})).boxed()), _=>None }
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Foundation.CliArgs",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
