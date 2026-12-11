//! Boundary inputs for X core decisions.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "scanMutation" => [
            "query { a } mutation { b }",
            "# mutation\nquery { a }",
            "query { a(x: \"\"\"mutation\"\"\") }",
            "\u{feff}query { a }",
            "{ a }",
            "mutation { b }",
            "query { a(x: \"mutation\") }",
        ]
        .into_iter()
        .map(|document| json!({"document": document}))
        .collect(),
        "oauthBaseString" => vec![
            json!({"method":"get","uri":"https://example.test", "parameters":[]}),
            json!({"method":"POST","uri":"https://example.test/a", "parameters":[["b","+"],["a","é"],["a","*"],["oauth_signature","ignored"]]}),
        ],
        "memoryProjection" => [0, 1, 100, 101].into_iter().map(|count| {
            let candidates: Vec<String> = (1..=count).map(|id| id.to_string()).collect();
            json!({"known":[], "candidates":candidates})
        }).chain(vec![
            json!({"known":[], "candidates":[]}),
            json!({"known":["1", "1"], "candidates":["2", "1", "2", "3"]}),
            json!({"known":["1"], "candidates":["", "a", "12345678901234567890123456789012", "123456789012345678901234567890123"]}),
        ]).collect(),
        "encodeRequestQuery" => vec![
            json!({"parameters":[]}),
            json!({"parameters":[["a","+"],["a","~"]]}),
            json!({"parameters":[["☃","é"],["*"," "]]}),
        ],
        "percentEncode" => ["", "~", "*", "+", " ", "é", "☃", "a/b"]
            .into_iter()
            .map(|input| json!({"input": input}))
            .collect(),
        "validUserId" => [
            "",
            "0",
            "123",
            "12345678901234567890123456789012",
            "123456789012345678901234567890123",
            "１２",
            "a",
        ]
        .into_iter()
        .map(|id| json!({"id": id}))
        .collect(),
        "envAllowed" => [
            json!({"primary":null,"legacy":null}),
            json!({"primary":"a","legacy":"a"}),
            json!({"primary":"a","legacy":"b"}),
            json!({"primary":"","legacy":"b"}),
        ]
        .into(),
        _ => Vec::new(),
    }
}
fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "scanMutation" => Some(
            (0u8..7, any::<u32>(), any::<bool>(), any::<bool>())
                .prop_map(|(kind, suffix, bom, second)| {
                    let operation = match kind {
                        0 => format!("query {{ field{suffix} }}"),
                        1 => format!("mutation {{ field{suffix} }}"),
                        2 => format!("{{ field{suffix} }}"),
                        3 => format!("# mutation\nquery {{ field{suffix} }}"),
                        4 => format!("query {{ field{suffix}(x: \"mutation\") }}"),
                        5 => format!("query {{ field{suffix}(x: \"\"\"mutation\"\"\") }}"),
                        _ => format!("# query\nmutation {{ field{suffix} }}"),
                    };
                    let document = format!("{}{}{}", if bom { "\u{feff}" } else { "" }, operation, if second { " mutation { b }" } else { "" });
                    json!({"document": document})
                })
                .boxed(),
        ),
        "oauthBaseString" => Some(proptest::collection::vec(("[a-z*+~ ]{0,8}", "[a-z*+~ ]{0,8}"), 0..8)
            .prop_map(|parameters| json!({"method":"POST", "uri":"https://example.test", "parameters":parameters})).boxed()),
        "memoryProjection" => Some((proptest::collection::vec(0u32..100, 0..30), proptest::collection::vec(0u32..100, 0..30)).prop_map(|(known, candidates)| json!({"known":known.into_iter().map(|id| id.to_string()).collect::<Vec<_>>(), "candidates":candidates.into_iter().map(|id| id.to_string()).collect::<Vec<_>>() })).boxed()),
        "encodeRequestQuery" => Some(
            proptest::collection::vec(("[a-z*+~ ]{0,12}", "[a-z*+~ ]{0,12}"), 0..8)
                .prop_map(|parameters| json!({"parameters":parameters}))
                .boxed(),
        ),
        "percentEncode" => Some(".{0,40}".prop_map(|input| json!({"input":input})).boxed()),
        "validUserId" => Some("[a-zA-Z0-9]{0,40}".prop_map(|id| json!({"id":id})).boxed()),
        "envAllowed" => Some(
            (
                proptest::option::of("[ab]{0,4}"),
                proptest::option::of("[ab]{0,4}"),
            )
                .prop_map(|(primary, legacy)| json!({"primary":primary,"legacy":legacy}))
                .boxed(),
        ),
        _ => None,
    }
}
fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Social.XCore",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
