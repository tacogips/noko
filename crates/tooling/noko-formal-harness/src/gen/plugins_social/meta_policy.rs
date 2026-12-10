//! Boundary and hostile input cases for Meta policy decisions.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn cases(function: &str) -> Vec<Value> {
    match function {
        "retryableStatus" => [0, 200, 408, 429, 500, 502, 503, 504, 599].into_iter().map(|n| json!({"status": n.to_string()})).collect(),
        "verifyPeer" => [(1,2,2),(1,2,0),(1,2,3),(1,1,1)].into_iter().map(|(l,e,a)| json!({"local":l.to_string(),"expected":e.to_string(),"actual":a.to_string()})).collect(),
        "frameAllowed" => [0,1,8191,8192,8193].into_iter().map(|n| json!({"size":n.to_string()})).collect(),
        "planValid" => [(5,"a","a",100,100,true),(5,"a","a",100,1000,true),(5,"a","a",100,1001,true),(5,"a","b",100,100,true),(5,"a","a",100,100,false),(4,"a","a",100,100,true),(5,"","",100,100,true)].into_iter().map(|(s,a,c,t,n,d)| json!({"schema":s.to_string(),"account":a,"operation":"op","confirmation":c,"created":t.to_string(),"now":n.to_string(),"digestMatches":d})).collect(),
        "typedDelete" => [("1","1"),("01","1"),("01","01"),("1"," 1"),("",""),("x","x")].into_iter().map(|(id,c)|json!({"id":id,"confirmation":c})).collect(),
        "adsId" => ["", "0", "001", "1", " 1", "x", "1/2"].into_iter().map(|id|json!({"id":id})).collect(),
        "accountMatchesPath" => [("act_1","act_1"),("act_1","act_2"),("act_","act_"),("1","1")].into_iter().map(|(a,p)|json!({"account":a,"firstSegment":p})).collect(),
        "queryNameAllowed" => [("access_token", vec![]),("ACCESS_TOKEN", vec![]),("method", vec![]),("fields", vec![]),("fields", vec!["fields"]),("bad-name", vec![]),("", vec![])].into_iter().map(|(n,e)|json!({"name":n,"existing":e})).collect(),
        "catalogOps" => ["reader", "writer", "deleter", "other"].into_iter().map(|tier|json!({"tier":tier})).collect(),
        "sensitiveField" => ["access_token", "ACCESS-TOKEN", "client_secret", "code", "safe"].into_iter().map(|name|json!({"name":name})).collect(),
        "scrubField" => ["access_token", "ACCESS-TOKEN", "client_secret", "code", "safe"].into_iter().map(|name|json!({"name":name,"value":"marker"})).collect(),
        "publicTransportUpload" => vec![json!({})],
        "pausedBodyAllowed" => vec![json!({"valid":true,"fields":[["status","PAUSED"]]}),json!({"valid":true,"fields":[["status","ACTIVE"]]}),json!({"valid":false,"fields":[["status","PAUSED"]]}),json!({"valid":true,"fields":[]}),json!({"valid":true,"fields":[["status","PAUSED"],["status","PAUSED"]]})],
        "retryable" => ["dns","connect","tls","requestWriting","responseReading","other"].into_iter().flat_map(|stage|["timeout","offline","connectionRefused","reset","other"].into_iter().map(move |cause|json!({"stage":stage,"cause":cause}))).collect(),
        "cursorAllowed" => (0u32..64).map(|n|json!({"https":n&1!=0,"hostMatches":n&2!=0,"noPort":n&4!=0,"noUserInfo":n&8!=0,"noFragment":n&16!=0,"versionMatches":n&32!=0})).collect(),
        "consume" => [(0,0,0,0,0,0,0,0),(0,0,0,1,1,1,1,1),(0,0,0,1,1,1,2,1),(1,1,1,2,2,2,1,1),(1,1,1,1,2,2,0,0)].into_iter().map(|(p,i,b,mp,mi,mb,ai,ab)|json!({"pages":p.to_string(),"items":i.to_string(),"bytes":b.to_string(),"maxPages":mp.to_string(),"maxItems":mi.to_string(),"maxBytes":mb.to_string(),"addItems":ai.to_string(),"addBytes":ab.to_string()})).collect(),
        "catalogMethod" => ["reader", "writer", "deleter", "other"].into_iter().map(|tier|json!({"tier":tier})).collect(),
        "reservedNames" => vec![json!({})],
        "retryableError" => [true,false].into_iter().flat_map(|transport|["dns","connect","tls","requestWriting","responseReading","other"].into_iter().flat_map(move |stage| [vec![],vec!["timeout"],vec!["other","reset"],vec!["connectionRefused"]].into_iter().map(move |causes|json!({"isTransport":transport,"stage":stage,"causes":causes})))).collect(),
        "validJsonProjection" => vec![json!({"syntaxValid":true,"byteCount":"10","objectKeys":[["a"]]}),json!({"syntaxValid":true,"byteCount":"20","objectKeys":[["a","a"]]}),json!({"syntaxValid":false,"byteCount":"1","objectKeys":[]}),json!({"syntaxValid":true,"byteCount":"128","objectKeys":[["root"],["one"],["two"],["three"],["nested","nested"]]}),json!({"syntaxValid":true,"byteCount":"128","objectKeys":[["root"],["one"],["two"],["three"],["distinct","other"]]})],
        _ => vec![],
    }
}
pub fn boundaries(function: &str) -> Vec<Value> {
    cases(function)
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    let result: BoxedStrategy<Value> = match function {
        "retryableStatus" => any::<u16>().prop_map(|n|json!({"status":n.to_string()})).boxed(),
        "verifyPeer" => (any::<u32>(),any::<u32>(),any::<u32>()).prop_map(|(l,e,a)|json!({"local":l.to_string(),"expected":e.to_string(),"actual":a.to_string()})).boxed(),
        "frameAllowed" => any::<u32>().prop_map(|n|json!({"size":n.to_string()})).boxed(),
        "planValid" => (any::<u8>(),any::<u32>(), any::<u32>(),any::<bool>(),any::<bool>()).prop_map(|(schema,created,age,matches,confirm)| { let account=format!("act_{created}"); json!({"schema":schema.to_string(),"account":account,"operation":"create","confirmation":if confirm {account.clone()} else {"other".to_owned()},"created":created.to_string(),"now":(u64::from(created)+u64::from(age)).to_string(),"digestMatches":matches}) }).boxed(),
        "typedDelete" => (any::<u32>(), any::<bool>()).prop_map(|(n,same)| {let id=n.to_string(); json!({"id":id,"confirmation":if same {id.clone()} else {format!("0{id}")}})}).boxed(),
        "adsId" => any::<u32>().prop_map(|n|json!({"id":n.to_string()})).boxed(),
        "accountMatchesPath" => (any::<u32>(),any::<bool>()).prop_map(|(n,same)| {let account=format!("act_{n}"); json!({"account":account,"firstSegment":if same {account.clone()} else {"act_1".to_owned()}})}).boxed(),
        "queryNameAllowed" => any::<u32>().prop_map(|n|json!({"name":format!("field_{n}"),"existing":[]})).boxed(),
        "catalogOps" | "catalogMethod" => any::<u32>().prop_map(|n|json!({"tier":format!("other{n}")})).boxed(),
        "sensitiveField" => any::<u32>().prop_map(|n|json!({"name":format!("field_{n}")})).boxed(),
        "scrubField" => any::<u32>().prop_map(|n|json!({"name":"access_token","value":format!("v{n}")})).boxed(),
        "pausedBodyAllowed" => (any::<u32>(),any::<bool>()).prop_map(|(n,valid)|json!({"valid":valid,"fields":[["status",format!("status{n}")]]})).boxed(),
        "consume" => (0u32..1000,0u32..1000,0u32..1000).prop_map(|(p,i,b)|json!({"pages":"0","items":"0","bytes":"0","maxPages":p.to_string(),"maxItems":i.to_string(),"maxBytes":b.to_string(),"addItems":"1","addBytes":"1"})).boxed(),
        "retryableError" => (any::<bool>(),0usize..6,proptest::collection::vec(0usize..5,0..5)).prop_map(|(transport,stage,causes)|json!({"isTransport":transport,"stage":(["dns","connect","tls","requestWriting","responseReading","other"][stage]),"causes":causes.into_iter().map(|i|["timeout","offline","connectionRefused","reset","other"][i]).collect::<Vec<_>>()})).boxed(),
        "validJsonProjection" => (10u32..10000,any::<bool>()).prop_map(|(n,dup)|json!({"syntaxValid":true,"byteCount":(n+20).to_string(),"objectKeys":if dup {vec![vec!["a","a"]]} else {vec![vec!["a"]]}})).boxed(),
        _ => {let values=exhaustive_domain(function)?; proptest::sample::select(values).boxed()}
    };
    Some(result)
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|v| v.len())
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    match function {
        "retryable" | "cursorAllowed" | "publicTransportUpload" | "reservedNames" => {
            Some(cases(function))
        }
        _ => None,
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Social.MetaPolicy",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
