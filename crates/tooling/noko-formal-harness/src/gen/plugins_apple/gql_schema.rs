use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn boundaries(function: &str) -> Vec<Value> {
    if function == "nestedVariableValidation" {
        return vec![
            json!({"nested":false,"name":"ok"}),
            json!({"nested":true,"name":"missing"}),
        ];
    }
    if function == "validSchemaType" {
        return vec![
            json!({"type":"Int", "value":0}),
            json!({"type":"Int", "value":2147483647}),
            json!({"type":"Int", "value":-2147483648_i64}),
            json!({"type":"Int", "value":null}),
            json!({"type":"Int", "value":"1"}),
            json!({"type":"Float", "value":{"$float":"0.5"}}),
            json!({"type":"Float", "value":1}),
            json!({"type":"Float", "value":null}),
            json!({"type":"String", "value":""}),
            json!({"type":"String", "value":null}),
            json!({"type":"Boolean", "value":false}),
            json!({"type":"Boolean", "value":true}),
            json!({"type":"Boolean", "value":null}),
            json!({"type":"ID", "value":"id"}),
            json!({"type":"ID", "value":null}),
            json!({"type":"IntList", "value":[1, 2]}),
            json!({"type":"IntList", "value":[]}),
            json!({"type":"IntList", "value":[null, 0]}),
            json!({"type":"IntList", "value":null}),
            json!({"type":"IntList", "value":[1, "bad"]}),
            json!({"type":"SampleInput", "value":{"name":"x", "count":3}}),
            json!({"type":"SampleInput", "value":{"count":3}}),
            json!({"type":"SampleInput", "value":{"name":"x", "extra":true}}),
            json!({"type":"SampleInput", "value":{"name":null}}),
            json!({"type":"SampleInput", "value":null}),
            json!({"type":"Color", "value":"RED"}),
            json!({"type":"Color", "value":"BLUE"}),
            json!({"type":"Color", "value":null}),
        ];
    }
    if function == "catalogNames" {
        return ["reader", "full", "helper"]
            .into_iter()
            .map(|role| json!({"role":role}))
            .collect();
    }
    if function == "coerceFloatInt" {
        return ["0", "1", "-1"]
            .into_iter()
            .map(|value| json!({"value": value}))
            .collect();
    }
    if function != "searchSchemaNames" {
        return vec![];
    }
    [
        "", "calendar", "mail", "list", "write", "MAIL", "missing", "café", "東京",
    ]
    .into_iter()
    .flat_map(|query| {
        ["reader", "full", "helper"]
            .into_iter()
            .map(move |role| json!({"role": role, "query": query}))
    })
    .collect()
}
fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "nestedVariableValidation" {
        return Some(
            (any::<bool>(), "[a-z]{1,16}")
                .prop_map(|(nested, name)| json!({"nested":nested,"name":name}))
                .boxed(),
        );
    }
    if function == "validSchemaType" {
        return Some(prop_oneof![
            any::<i32>().prop_map(|n| json!({"type":"Int", "value": n})),
            any::<i32>().prop_map(|n| json!({"type":"Float", "value": n})),
            any::<i32>().prop_map(|n| json!({"type":"Float", "value":{"$float":format!("{n}.5")}})),
            "[a-zA-Z0-9]{0,30}".prop_map(|s| json!({"type":"String", "value":s})),
            "[a-zA-Z0-9]{0,30}".prop_map(|s| json!({"type":"ID", "value":s})),
            proptest::collection::vec(any::<i32>(), 0..8).prop_map(|v| json!({"type":"IntList", "value":v})),
            ("[a-zA-Z0-9]{0,20}", any::<i32>()).prop_map(|(name, count)| json!({"type":"SampleInput", "value":{"name":name, "count":count}})),
            "[A-Z]{1,12}".prop_map(|s| json!({"type":"Color", "value":s})),
        ].boxed());
    }
    if function == "catalogNames" {
        return Some(
            proptest::sample::select(vec!["reader", "full", "helper"])
                .prop_map(|role| json!({"role":role}))
                .boxed(),
        );
    }
    if function == "coerceFloatInt" {
        return Some(
            any::<i64>()
                .prop_map(|value| json!({"value":value.to_string()}))
                .boxed(),
        );
    }
    (function == "searchSchemaNames").then(|| {
        (
            proptest::sample::select(vec!["reader", "full", "helper"]),
            "[A-Za-z]{1,20}",
        )
            .prop_map(|(role, query)| json!({"role": role, "query": query}))
            .boxed()
    })
}
fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|domain| domain.len())
}
fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    (function == "catalogNames").then(|| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Apple.GqlSchema",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
