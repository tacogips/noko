//! Shared-domain inputs for Webhooky security adapters.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "pruneExpired" => vec![json!({"now":"-10","store":{"maxCapacity":"2","entries":[{"sourceId":"source","replayId":"id:delivery","expiresAt":"-11"}]}}), json!({"now":"10","store":{"maxCapacity":"2","entries":[{"sourceId":"source","replayId":"id:delivery","expiresAt":"9"}]}}), json!({"now":"10","store":{"maxCapacity":"2","entries":[{"sourceId":"source","replayId":"id:delivery","expiresAt":"10"}]}})],
        "verifyAndRecordWorkflow" | "stepVerifyAndRecord" => ["9", "10", "11"].into_iter().flat_map(|expiry| [false, true].into_iter().map(move |timestamp_body| {
            let (kind, delivery, signature, replay_id) = if timestamp_body {
                ("timestampBodyV1", Value::Null, "10.body", "hash:10.body")
            } else {
                ("svixV1", json!("delivery"), "delivery.10.body", "id:delivery")
            };
            json!({"retentionSecs":"10","sourceId":"source","inp":{"profile":{"kind":kind,"fields":{}},"secret":"secret","msg":{"deliveryId":delivery,"timestamp":"10","body":"body"},"candidateSigs":[["v1",signature]],"now":"10","maxSkew":"5"},"store":{"maxCapacity":"2","entries":[{"sourceId":"source","replayId":replay_id,"expiresAt":expiry}]}})
        })).collect(),
        "reconnectBackoff" => [0_u32, 1, 2, 20, 21, 22, u32::MAX].into_iter().flat_map(|attempt| [0_u64, 1, u64::MAX].into_iter().flat_map(move |initial| [0_u64, 1, u64::MAX].into_iter().map(move |max| json!({"attempt":attempt.to_string(),"initialMs":initial.to_string(),"maxMs":max.to_string()})))).collect(),
        "encodeSignedMessage" => vec![json!({"profile":{"kind":"svixV1","fields":{}},"msg":{"deliveryId":"x","timestamp":"0","body":""}}),json!({"profile":{"kind":"timestampBodyV1","fields":{}},"msg":{"deliveryId":null,"timestamp":u64::MAX.to_string(),"body":"."}})],
        "ingestRelayRecord" => vec![json!({"cfg":{"sourceId":"","includeFetched":false},"record":{"t":"0","fetched":true,"payloadHash":""}})],
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "pruneExpired" => Some((0i64..100_000, -1i64..=1, "[a-z]{1,10}").prop_map(|(now, delta, source)| json!({"now":now.to_string(),"store":{"maxCapacity":"2","entries":[{"sourceId":source,"replayId":"id:delivery","expiresAt":(now+delta).to_string()}]}})).boxed()),
        "verifyAndRecordWorkflow" | "stepVerifyAndRecord" => Some((0i64..100_000, -1i64..=1, "[a-z]{1,10}").prop_map(|(now, delta, source)| json!({"retentionSecs":"10","sourceId":source,"inp":{"profile":{"kind":"svixV1","fields":{}},"secret":"secret","msg":{"deliveryId":"delivery","timestamp":now.to_string(),"body":"body"},"candidateSigs":[["v1",format!("delivery.{now}.body")]],"now":now.to_string(),"maxSkew":"5"},"store":{"maxCapacity":"2","entries":[{"sourceId":source,"replayId":"id:delivery","expiresAt":(now+delta).to_string()}]}})).boxed()),
        "verifyHmacRequest" => Some((any::<bool>(), "[a-zA-Z0-9_-]{1,12}", 0u16..1000, "[a-z0-9.]{0,12}", 0u8..4, any::<bool>(), 0u8..100).prop_map(|(svix,id,t,body,case,valid,skew)| {
            let actual_id = if svix { Some(id.clone()) } else { None };
            let encoded = if svix { format!("{id}.{t}.{body}") } else { format!("{t}.{body}") };
            let candidate = if valid { encoded } else { "not-a-match".to_string() };
            json!({"inp":{"profile":{"kind":if svix {"svixV1"} else {"timestampBodyV1"},"fields":{}},"secret":"secret","msg":{"deliveryId":if case == 0 && svix {None} else {actual_id},"timestamp":t.to_string(),"body":body},"candidateSigs":[["v1",candidate]],"now":(u32::from(t) + if case == 1 {u32::from(skew)+1} else if case == 2 {u32::from(skew)} else {0}).to_string(),"maxSkew":skew.to_string()}})
        }).boxed()),
        "reconnectBackoff" => Some((any::<u32>(),any::<u64>(),any::<u64>()).prop_map(|(a,i,m)| json!({"attempt":a.to_string(),"initialMs":i.to_string(),"maxMs":m.to_string()})).boxed()),
        "ingestRelayRecord" => Some(("[a-z]{0,12}",any::<bool>(),any::<i64>(),any::<bool>(),"[a-z0-9]{0,20}").prop_map(|(s,include,t,fetched,payload)| json!({"cfg":{"sourceId":s,"includeFetched":include},"record":{"t":t.to_string(),"fetched":fetched,"payloadHash":payload}})).boxed()),
        "encodeSignedMessage" => Some((any::<bool>(),"[a-zA-Z0-9_-]{1,12}",any::<u64>(),"[a-z0-9.]{0,20}").prop_map(|(svix,id,t,body)| json!({"profile":{"kind":if svix {"svixV1"} else {"timestampBodyV1"},"fields":{}},"msg":{"deliveryId":if svix {Some(id)} else {None},"timestamp":t.to_string(),"body":body}})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.SocialWebApple.WebhookySecurity",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
