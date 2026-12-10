use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "cacheDeltaAllowed" {
        return [(0, 2), (10000, 288895), (10001, 288925), (2000, 799999), (2000, 800000), (2000, 800001)]
            .into_iter().map(|(rows, bytes)| json!({"rows": rows.to_string(), "bytes": bytes.to_string(), "maxRows":"10000", "maxBytes":"800000"})).collect();
    }
    if function == "relativePathAllowed" {
        return vec![
            json!({"parts":["state.json"], "allowRoot":false}),
            json!({"parts":["..", "outside", "state.json"], "allowRoot":false}),
            json!({"parts":["link", "state.json"], "allowRoot":false}),
        ];
    }
    if function == "sdkValidate" {
        return vec![
            json!({"operation":true,"template":false,"timeout":"1","remaining":"1"}),
            json!({"operation":true,"template":true,"timeout":"1","remaining":"1"}),
            json!({"operation":false,"template":true,"timeout":"0","remaining":"1"}),
        ];
    }
    if function != "lookupSelectionAllowed" {
        return Vec::new();
    }
    vec![
        json!({"fields":[]}),
        json!({"fields":["posts"]}),
        json!({"fields":["posts","posts"]}),
        json!({"fields":["unknown"]}),
        json!({"fields":["posts","pageInfo","lookupAvailability"]}),
    ]
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "cacheDeltaAllowed" {
        return Some((1usize..20, 10usize..523).prop_map(|(rows, extra)| {
            let values: Vec<Value> = (1..=rows).map(|id| json!({"id":id.to_string(),"username":"u"})).collect();
            let bytes = serde_json::to_vec(&values).map_or(0, |data| data.len()) + extra;
            json!({"rows":rows.to_string(),"bytes":bytes.to_string(),"maxRows":"10000","maxBytes":"800000"})
        }).boxed());
    }
    if function == "relativePathAllowed" {
        return Some(
            (any::<u32>(), 0u8..3)
                .prop_map(|(id, shape)| {
                    let filename = format!("state-{id}.json");
                    let parts = match shape {
                        0 => vec![filename],
                        1 => vec!["..".into(), "outside".into(), filename],
                        _ => vec!["link".into(), filename],
                    };
                    json!({"parts":parts, "allowRoot":false})
                })
                .boxed(),
        );
    }
    if function == "sdkValidate" {
        return Some((any::<bool>(), any::<bool>(), any::<u8>(), any::<u8>())
            .prop_map(|(operation, template, timeout, remaining)| json!({"operation":operation,"template":template,"timeout":timeout.to_string(),"remaining":remaining.to_string()})).boxed());
    }
    (function == "lookupSelectionAllowed").then(|| {
        proptest::collection::vec(
            prop::sample::select(vec!["posts", "pageInfo", "lookupAvailability", "unknown"]),
            0..6,
        )
        .prop_map(|fields| json!({"fields": fields}))
        .boxed()
    })
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Social.XReadGuards",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
