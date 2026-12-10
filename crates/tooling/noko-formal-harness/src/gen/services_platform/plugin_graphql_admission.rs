//! Inputs for plugin root scope classification.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn input(n: u32, which: u8, mutation: bool) -> Value {
    let name = match which % 3 {
        0 => "plugin".to_owned(),
        1 => "runPluginAction".to_owned(),
        _ => format!("fixtureUnknown{n}"),
    };
    json!({"field":{"kind":{"kind":if mutation {"mutation"} else {"query"},"fields":{}},"name":name,"target":null}})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    if matches!(function, "authorizeField" | "authorizeDocument") {
        let ctx = json!({"pluginId":"example", "effectiveScopes":["plugin:read", "plugin:run"], "active":true, "confinementEstablished":true});
        let fields: Vec<_> = (0..3)
            .flat_map(|n| {
                [false, true].map(move |m| {
                    let mut f = input(0, n, m)["field"].clone();
                    f["target"] = json!("example");
                    f
                })
            })
            .collect();
        return if function == "authorizeField" {
            fields
                .into_iter()
                .map(|field| json!({"invocation":ctx,"field":field}))
                .collect()
        } else {
            fields
                .into_iter()
                .map(|field| json!({"invocation":ctx,"operations":[[field]]}))
                .collect()
        };
    }
    if function == "requiredScope" {
        (0..3)
            .flat_map(|n| [false, true].map(move |m| input(0, n, m)))
            .collect()
    } else {
        vec![]
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if matches!(function, "authorizeField" | "authorizeDocument") {
        let is_field = function == "authorizeField";
        return Some((any::<u32>(), 0u8..3, any::<bool>(), any::<bool>(), any::<bool>()).prop_map(move |(n, which, mutation, active, target_matches)| {
            let ctx = json!({"pluginId":"example", "effectiveScopes":["plugin:read", "plugin:run"], "active":active, "confinementEstablished":true});
            let mut field = input(n, which, mutation)["field"].clone();
            field["target"] = json!(if target_matches { "example" } else { "other" });
            if is_field { json!({"invocation":ctx,"field":field}) } else { json!({"invocation":ctx,"operations":[[field]]}) }
        }).boxed());
    }
    (function == "requiredScope").then(|| {
        (any::<u32>(), 0u8..3, any::<bool>())
            .prop_map(|(n, k, m)| input(n, k, m))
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
    module: "Services.PluginGraphqlAdmission",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
