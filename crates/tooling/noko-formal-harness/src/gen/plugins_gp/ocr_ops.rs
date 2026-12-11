use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "diagnosticBearerContext" {
        return vec![
            json!({"prefix":"failure", "token":"abc123", "suffix":"retry"}),
            json!({"prefix":"", "token":"X", "suffix":""}),
        ];
    }
    if function == "claimsValid" {
        return [
            (0_u64, 3600_u64),
            (1, 3600),
            (1, 3601),
            (9_223_372_036_854_772_207, 9_223_372_036_854_775_807),
        ]
        .into_iter()
        .map(|(issued, expiry)| json!({"issued":issued.to_string(), "expiry":expiry.to_string()}))
        .collect();
    }
    if function == "trustedTokenUri" {
        return [
            None,
            Some("https://oauth2.googleapis.com/token"),
            Some("http://oauth2.googleapis.com/token"),
            Some("https://evil.example/token"),
        ]
        .into_iter()
        .map(|token_uri| json!({"tokenUri":token_uri}))
        .collect();
    }
    if function == "selectProvider" {
        return (0u64..=2)
            .flat_map(|profile| {
                (0u64..=2)
                    .map(move |product| json!({"profileCount": profile.to_string(), "productCount": product.to_string()}))
            })
            .collect();
    }
    if function == "discoveryExtraMethodAccepted" {
        return vec![json!({"extraMethod": false}), json!({"extraMethod": true})];
    }
    if function == "deleteAllows" {
        return ["reader", "writer", "deleter"]
            .into_iter()
            .map(|cap| json!({"cap":{"kind":cap,"fields":{}}}))
            .collect();
    }
    if function == "validPathParameter" {
        return [
            "",
            ".",
            "..",
            "../secret",
            "a/../b",
            "%2F",
            "a/b",
            "ordinary",
        ]
        .into_iter()
        .map(|value| json!({"value":value}))
        .collect();
    }
    if function == "diagnosticBearerMessage" {
        return ["token", "abc123", "Z"]
            .into_iter()
            .map(|token| json!({"token":token}))
            .collect();
    }
    if function == "errorEnvelopeOutcome" {
        return ["reader", "writer", "deleter"]
            .into_iter()
            .flat_map(|cap| {
                [true, false]
                    .into_iter()
                    .map(move |failure| json!({"cap":{"kind":cap,"fields":{}},"failure":failure}))
            })
            .collect();
    }
    if function == "serviceAccountAllowed" {
        return [
            None,
            Some("https://oauth2.googleapis.com/token"),
            Some("https://evil.example/token"),
            Some("http://oauth2.googleapis.com/token"),
        ]
        .into_iter()
        .flat_map(|token_uri| {
            ["service@example.invalid", ""]
                .into_iter()
                .map(move |email| json!({"email":email, "tokenUri":token_uri}))
        })
        .collect();
    }
    if function == "diagnosticSensitiveKey" {
        return [
            "Authorization",
            "access_token",
            "client-secret",
            "password",
            "message",
            "other",
        ]
        .into_iter()
        .map(|key| json!({"key":key}))
        .collect();
    }
    if function != "executableAllows" {
        return Vec::new();
    }
    let variants = ["ocrReader", "ocrWriter", "ocrDeleter", "ocrFull"];
    variants.into_iter().flat_map(|executable|variants.into_iter().map(move |tier|json!({"executable":{"kind":executable,"fields":{}},"tier":{"kind":tier,"fields":{}}}))).collect()
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "diagnosticBearerContext" => Some(("[AC-Za-cz0-9]{0,16}", "[A-Za-z0-9]{1,16}", "[A-Za-z0-9]{0,16}")
            .prop_map(|(prefix, token, suffix)| json!({"prefix":prefix,"token":token,"suffix":suffix})).boxed()),
        "claimsValid" => Some((0_u64..1_000_000, 0_u64..1_000_000).prop_map(|(issued, delta)|
            json!({"issued":issued.to_string(), "expiry":(issued + delta).to_string()})).boxed()),
        "trustedTokenUri" => Some(
            prop::option::of(prop_oneof![
                Just("https://oauth2.googleapis.com/token".to_owned()),
                "https?://[a-z]{1,15}\\.example/token"
            ])
            .prop_map(|token_uri| json!({"tokenUri":token_uri}))
            .boxed(),
        ),
        "selectProvider" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "discoveryExtraMethodAccepted" => {
            Some(proptest::sample::select(boundaries(function)).boxed())
        }
        "deleteAllows" => Some(proptest::sample::select(boundaries(function)).boxed()),
        "validPathParameter" => Some(
            prop_oneof![
                proptest::sample::select(boundaries(function)),
                "[a-zA-Z0-9%./_-]{0,30}".prop_map(|value| json!({"value":value}))
            ]
            .boxed(),
        ),
        "diagnosticBearerMessage" => Some(
            "[A-Za-z0-9]{1,30}"
                .prop_map(|token| json!({"token":token}))
                .boxed(),
        ),
        "serviceAccountAllowed" => Some(
            (
                "[a-z]{0,20}",
                prop::option::of(prop_oneof![
                    Just("https://oauth2.googleapis.com/token".to_owned()),
                    "https?://[a-z]{1,15}\\.example/token"
                ]),
            )
                .prop_map(|(email, token_uri)| json!({"email":email,"tokenUri":token_uri}))
                .boxed(),
        ),
        "diagnosticSensitiveKey" => Some(
            prop_oneof![
                proptest::sample::select(boundaries(function)),
                "[A-Za-z_-]{0,24}".prop_map(|key| json!({"key":key}))
            ]
            .boxed(),
        ),
        "errorEnvelopeOutcome" | "executableAllows" => {
            Some(proptest::sample::select(boundaries(function)).boxed())
        }
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "selectProvider" => Some(9),
        "discoveryExtraMethodAccepted" => Some(2),
        "deleteAllows" => Some(3),
        "executableAllows" => Some(16),
        "errorEnvelopeOutcome" => Some(6),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Productivity.OcrOps",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
