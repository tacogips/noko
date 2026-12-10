//! Boundary and hostile TikTok Business cases.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn boundaries(function: &str) -> Vec<Value> {
    match function {
 "allowsHttpRetry" => [false,true].into_iter().flat_map(|write| [200,408,429,500,599,600].into_iter().flat_map(move |status| [0,1,2,3].into_iter().map(move |attempts|json!({"write":write,"status":status.to_string(),"attempts":attempts.to_string()})))).collect(),
 "backoff" => (0..5).map(|n|json!({"attempts":n.to_string()})).collect(),
 "duplicateKeysValid" => vec![json!({"syntaxValid":true,"objectKeys":[["x","x"]]}),json!({"syntaxValid":true,"objectKeys":[["x","y"]]}),json!({"syntaxValid":false,"objectKeys":[]})],
 "requiredKeys" => vec![json!({"isObject":true,"keys":["a","b"],"required":["a"]}),json!({"isObject":true,"keys":[],"required":["a"]}),json!({"isObject":false,"keys":[],"required":[]})],
 "profileAllowed" => [false,true].into_iter().flat_map(|exists| [false,true].into_iter().map(move |capability|json!({"exists":exists,"capability":capability}))).collect(),
 "envelopeAccepted" => [200,400].into_iter().flat_map(|status| [json!(null),json!(0),json!(1),json!("0")].into_iter().flat_map(move |code| [false,true].into_iter().map(move |has_data|json!({"status":status.to_string(),"code":code.clone(),"hasData":has_data})))).collect(),
 "reportDatesValid" => [(0,30,30),(0,31,31),(31,30,31),(1,1,0),(1,1,1)].into_iter().map(|(s,e,n)|json!({"start":s.to_string(),"end":e.to_string(),"now":n.to_string()})).collect(),
 "paginationValid" => [0,1,1000,1001,1000000,1000001].into_iter().flat_map(|page|[0,1,1000,1001].into_iter().map(move |page_size|json!({"page":page.to_string(),"pageSize":page_size.to_string()}))).collect(),
 "operationPath" => ["advertisers.list","advertisers.get","campaigns.list","adgroups.list","ads.list","reports.integrated","unknown"].into_iter().map(|operation|json!({"operation":operation})).collect(),
 "classifyTransport" => [false,true].into_iter().flat_map(|transport| [false,true].into_iter().flat_map(move |not_dispatched| ["timeout","offline","connectionRefused","reset","other"].into_iter().map(move |cause|json!({"transport":transport,"notDispatched":not_dispatched,"stage":"connect","lastStage":"connect","cause":cause})))).collect(),
 "prepareUpdate" => [false,true].into_iter().map(|capability|json!({"capability":capability,"operations":["ads.status.update"],"advertisers":["1"],"operation":"ads.status.update","advertiser":"1","resourceId":"123","resourceFamily":"MANUAL","status":"ENABLE","confirmStatus":"ENABLE"})).collect(),
 "writeOperationAllowed" => ["campaigns.status.update","adgroups.status.update","ads.status.update","ads.list","unknown"].into_iter().map(|operation|json!({"operation":operation})).collect(),
 _ => vec![],
}
}
fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    let generated: Option<BoxedStrategy<Value>> = match function {
        "allowsHttpRetry" => Some((any::<bool>(), any::<u16>(), 0u32..6).prop_map(|(write, status, attempts)| json!({"write":write,"status":status.to_string(),"attempts":attempts.to_string()})).boxed()),
        "backoff" => Some(any::<u32>().prop_map(|attempts| json!({"attempts":attempts.to_string()})).boxed()),
        "paginationValid" => Some((0u32..1_000_005, 0u32..1005).prop_map(|(page,size)| json!({"page":page.to_string(),"pageSize":size.to_string()})).boxed()),
        "reportDatesValid" => Some((0u32..1000,0u32..1000,0u32..1000).prop_map(|(start,end,now)| json!({"start":start.to_string(),"end":end.to_string(),"now":now.to_string()})).boxed()),
        "duplicateKeysValid" => Some((any::<u32>(),any::<bool>()).prop_map(|(n,duplicate)| { let key=format!("key{n}"); json!({"syntaxValid":true,"objectKeys":[[key,if duplicate {key.clone()} else {"other".to_owned()}]]}) }).boxed()),
        "requiredKeys" => Some((any::<u32>(),any::<bool>()).prop_map(|(n,present)| { let key=format!("key{n}"); json!({"isObject":true,"keys":if present {vec![key.clone()]} else {vec![]},"required":[key]}) }).boxed()),
        "envelopeAccepted" => Some((any::<u16>(),any::<i32>(),any::<bool>()).prop_map(|(status,code,data)|json!({"status":status.to_string(),"code":code,"hasData":data})).boxed()),
        "operationPath" | "writeOperationAllowed" => Some(any::<u32>().prop_map(|n|json!({"operation":format!("unknown{n}")})).boxed()),
        "classifyTransport" => Some((any::<bool>(),any::<bool>(),0usize..7,0usize..7,0usize..5).prop_map(|(transport,not_dispatched,stage,last,cause)|json!({"transport":transport,"notDispatched":not_dispatched,"stage":(["none","dns","connect","tls","requestWriting","requestWritten","response"][stage]),"lastStage":(["none","dns","connect","tls","requestWriting","requestWritten","response"][last]),"cause":(["timeout","offline","connectionRefused","reset","other"][cause])})).boxed()),
        "prepareUpdate" => Some((any::<u32>(),any::<bool>()).prop_map(|(n,capability)|json!({"capability":capability,"operations":["ads.status.update"],"advertisers":["1"],"operation":"ads.status.update","advertiser":"1","resourceId":n.to_string(),"resourceFamily":"MANUAL","status":"ENABLE","confirmStatus":"ENABLE"})).boxed()),
        _ => None,
    };
    if generated.is_some() {
        return generated;
    }
    let values = boundaries(function);
    if values.is_empty() {
        None
    } else {
        Some(proptest::sample::select(values).boxed())
    }
}
fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|values| values.len())
}
fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    (function == "profileAllowed").then(|| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Social.TikTok",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
