use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn boundaries(function: &str) -> Vec<Value> {
    if function == "extractJsonPayload" {
        return [
            "",
            "no JSON here",
            "null",
            "42",
            "{}",
            "[]",
            "prefix {\"message\":\"nested { braces } in a string\",\"value\":[1,2]} suffix",
            "prefix {\"message\":\"unterminated",
            "prefix {\"outer\": {\"inner\": 1}",
            "```json\n{\"escaped\":\"a \\\"}\\\" b\"}\n```",
        ]
        .into_iter()
        .map(|input| json!({"input": input}))
        .collect();
    }
    if function != "validateFeedXml" {
        return vec![];
    }
    [
        "",
        "<rss/>",
        "<rss><channel/></rss>",
        "<!DOCTYPE rss><rss/>",
        "<!ENTITY x SYSTEM 'file:///etc/passwd'>",
        "<!DOCTYPE rss [<!ENTITY x SYSTEM 'https://example.invalid/external'>]><rss>&x;</rss>",
        "<!DOCTYPE lolz [<!ENTITY a 'ha'><!ENTITY b '&a;&a;'><!ENTITY c '&b;&b;&b;&b;&b;&b;&b;&b;&b;&b;'><!ENTITY d '&c;&c;&c;&c;&c;&c;&c;&c;&c;&c;'>]><rss>&d;</rss>",
        "<!doctype rss>",
    ]
    .into_iter()
    .map(|xml| json!({"xml":xml}))
    .collect()
}
fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "extractJsonPayload" {
        return Some(
            prop_oneof![
                proptest::sample::select(boundaries(function)),
                "[a-zA-Z0-9 ]{0,60}".prop_map(|input| json!({"input": input}))
            ]
            .boxed(),
        );
    }
    if function != "validateFeedXml" {
        return None;
    }
    Some(
        prop_oneof![
            proptest::sample::select(boundaries(function)),
            "[a-zA-Z0-9 <>!/]{0,100}".prop_map(|xml| json!({"xml":xml}))
        ]
        .boxed(),
    )
}
fn no_size(_: &str) -> Option<usize> {
    None
}
fn no_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Web.Strategy",
    boundaries,
    strategy,
    exhaustive_domain_size: no_size,
    exhaustive_domain: no_domain,
};
