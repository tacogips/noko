use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "emailFixtureAccepted" => vec![
            json!({"recipient":""}),
            json!({"recipient":"x\r\nBcc: injected@example.invalid"}),
            json!({"recipient":"\"quoted local\"@example.invalid"}),
            json!({"recipient":"x".repeat(1000)}),
        ],
        "csvFieldPart" => ["", "a,b", "a\"b", "line1\nline2"]
            .into_iter()
            .map(|value| json!({"value":value}))
            .collect(),
        "verifyHeaders" => vec![
            json!({"id":"msg","timestamp":"1000","signature":"v2,GOOD  v1,bad v1,GOOD v1,GOOD","webhookId":null,"webhookTimestamp":null,"webhookSignature":null,"now":1300}),
            json!({"id":"msg","timestamp":"1000","signature":"   unknown,GOOD v1,bad    v1,GOOD v1,GOOD   ","webhookId":null,"webhookTimestamp":null,"webhookSignature":null,"now":1000}),
            json!({"id":null,"timestamp":"1000","signature":"v1,GOOD","webhookId":"msg","webhookTimestamp":"1000","webhookSignature":"v1,GOOD","now":700}),
            json!({"id":"msg","timestamp":null,"signature":"v1,GOOD","webhookId":null,"webhookTimestamp":null,"webhookSignature":null,"now":1000}),
            json!({"id":"msg","timestamp":"1000","signature":null,"webhookId":null,"webhookTimestamp":null,"webhookSignature":null,"now":1000}),
        ],
        "redactExact" => vec![
            json!({"secret":"key","encoded":true}),
            json!({"secret":"1","encoded":false}),
            json!({"secret":"12345678901234567890123456789012","encoded":false}),
        ],
        "issuedSecret" => vec![
            json!({"operation":"api-keys create","success":true,"redactIssued":false,"field":"token","activeMatches":true}),
            json!({"operation":"webhooks create","success":true,"redactIssued":false,"field":"signing_secret","activeMatches":false}),
            json!({"operation":"emails get","success":false,"redactIssued":true,"field":"token","activeMatches":false}),
        ],
        "contactPath" => vec![
            json!({"identifier":"a/b","segment":null,"audience":null}),
            json!({"identifier":"a/b","segment":null,"audience":"x"}),
            json!({"identifier":"%2F","segment":null,"audience":null}),
            json!({"identifier":"%2F","segment":null,"audience":"x"}),
            json!({"identifier":"..","segment":null,"audience":null}),
            json!({"identifier":"id","segment":"s","audience":null}),
            json!({"identifier":null,"segment":"","audience":"a"}),
        ],
        "readerOperations" | "writerOperations" => vec![json!({})],
        "matchCommand" => vec![
            json!({"words":[]}),
            json!({"words":["emails"]}),
            json!({"words":["emails", "attachments", "get", "extra"]}),
            json!({"words":["emails", "attachments"]}),
        ],
        "verifyWebhook" => vec![
            json!({"timestamp":1000,"now":1300,"secretValid":true,"candidates":[["v2",true],["v1",false],["v1",true],["v1",true]]}),
            json!({"timestamp":1000,"now":1301,"secretValid":true,"candidates":[["v1",true]]}),
            json!({"timestamp":1000,"now":700,"secretValid":true,"candidates":[["v1",true]]}),
            json!({"timestamp":1000,"now":699,"secretValid":true,"candidates":[["v1",true]]}),
        ],
        "environmentKey" => vec![
            json!({"explicit":null,"environment":null}),
            json!({"explicit":"","environment":"fallback"}),
            json!({"explicit":"chosen","environment":"other"}),
        ],
        "batchLimits" => [0, 1, 50, 51]
            .into_iter()
            .flat_map(|recipients| {
                [0, 1, 100, 101]
                    .into_iter()
                    .map(move |batch| json!({"recipients":recipients,"batch":batch}))
            })
            .collect(),
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "emailFixtureAccepted" => Some("[a-zA-Z0-9@.]{0,128}".prop_map(|recipient| json!({"recipient":recipient})).boxed()),
        "csvFieldPart" => Some("[a-zA-Z0-9,\"\n]{0,64}".prop_map(|value| json!({"value":value})).boxed()),
        "verifyHeaders" => Some((
            "[a-zA-Z0-9_-]{1,12}",
            0i32..100_000,
            -301i32..=301,
            0u8..8,
            prop::sample::select(vec!["v1,GOOD", "v2,GOOD v1,bad", "v2,bad  v1,GOOD v1,GOOD", "", "v1,bad"]),
            any::<bool>(),
        ).prop_map(|(id, timestamp, delta, missing, signature, fallback)| {
            let id = (missing != 1).then_some(id);
            let timestamp_text = (missing != 2).then(|| timestamp.to_string());
            let signature = (missing != 3).then_some(signature);
            let (webhook_id, webhook_timestamp, webhook_signature) = if fallback {
                (Some("fallback"), Some(timestamp.to_string()), Some("v1,GOOD"))
            } else { (None, None, None) };
            json!({"id":id,"timestamp":timestamp_text,"signature":signature,
                "webhookId":webhook_id,"webhookTimestamp":webhook_timestamp,
                "webhookSignature":webhook_signature,"now":i64::from(timestamp) + i64::from(delta)})
        }).boxed()),
        "redactExact" => Some(prop_oneof![Just(json!({"secret":"key","encoded":true})), "[0-9]{1,32}".prop_map(|secret| json!({"secret":secret,"encoded":false}))].boxed()),
        "issuedSecret" => Some((prop::sample::select(vec!["api-keys create", "webhooks create", "emails get", ""]),any::<bool>(),any::<bool>(),prop::sample::select(vec!["token", "signing_secret"]),any::<bool>()).prop_map(|(operation,success,redact_issued,field,active_matches)| json!({"operation":operation,"success":success,"redactIssued":redact_issued,"field":field,"activeMatches":active_matches})).boxed()),
        "contactPath" => Some((prop::option::of("[a-zA-Z0-9/%._ -]{0,12}"),prop::option::of("[a-zA-Z0-9/%._ -]{0,12}"),prop::option::of("[a-zA-Z0-9/%._ -]{0,12}")).prop_map(|(identifier,segment,audience)| json!({"identifier":identifier,"segment":segment,"audience":audience})).boxed()),
        "readerOperations" | "writerOperations" => Some(Just(json!({})).boxed()),
        "matchCommand" => Some(proptest::collection::vec(prop::sample::select(vec!["emails", "attachments", "get", "other"]), 0..6).prop_map(|words| json!({"words":words})).boxed()),
        "verifyWebhook" => Some((any::<i32>(), -400i32..=400, any::<bool>(), proptest::collection::vec((prop::sample::select(vec!["v1", "v2", "unknown"]), any::<bool>()), 0..5)).prop_map(|(timestamp, delta, secret, candidates)| json!({"timestamp":timestamp,"now":i64::from(timestamp)+i64::from(delta),"secretValid":secret,"candidates":candidates})).boxed()),
        "environmentKey" => Some((prop::option::of("[a-z]{0,12}"), prop::option::of("[a-z]{0,12}")).prop_map(|(explicit, environment)| json!({"explicit":explicit,"environment":environment})).boxed()),
        "batchLimits" => Some((0u8..=55, 0u8..=101).prop_map(|(recipients,batch)| json!({"recipients":recipients,"batch":batch})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "readerOperations" | "writerOperations" => Some(1),
        "issuedSecret" => Some(64),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    match function {
        "readerOperations" | "writerOperations" => Some(vec![json!({})]),
        "issuedSecret" => {
            let mut cases = Vec::new();
            for operation in ["api-keys create", "webhooks create", "emails get", ""] {
                for success in [false, true] {
                    for redact_issued in [false, true] {
                        for field in ["token", "signing_secret"] {
                            for active_matches in [false, true] {
                                cases.push(json!({"operation":operation,"success":success,"redactIssued":redact_issued,"field":field,"activeMatches":active_matches}));
                            }
                        }
                    }
                }
            }
            Some(cases)
        }
        _ => None,
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Messaging.Resend",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
