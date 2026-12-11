use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn variant(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
fn job(status: &str, lease: bool, stopped: bool, old: Option<u8>, archived: bool) -> Value {
    json!({"id":["1","2"],"status":variant(status),"lease":if lease {json!({"workerId":"1","incarnation":"2","token":"3","expiresAt":"10"})} else {Value::Null},"stoppedAt":if stopped {json!("8")} else {Value::Null},"result":old.map(|x|x.to_string()),"archived":archived})
}
fn statuses() -> [&'static str; 6] {
    [
        "queued",
        "leased",
        "succeeded",
        "failed",
        "cancelled",
        "lost",
    ]
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "isTerminal" => statuses()
            .into_iter()
            .map(|s| json!({"_a":variant(s)}))
            .collect(),
        "cancelJob" | "selectForArchiveEligible" => statuses()
            .into_iter()
            .flat_map(|s| {
                [false, true].into_iter().flat_map(move |l| {
                    [false, true]
                        .into_iter()
                        .map(move |t| json!({"job":job(s,l,t,None,false)}))
                })
            })
            .collect(),
        "decideComplete" => {
            let mut cases = Vec::new();
            for status in statuses() {
                for stopped in [false, true] {
                    for old in [None, Some(1), Some(2)] {
                        for typed in [false, true] {
                            for artifacts in [false, true] {
                                if old.is_some() && artifacts {
                                    continue;
                                }
                                cases.push(json!({"job":job(status,true,stopped,old,false),"worker":"1","currentIncarnation":"2","incarnation":"2","token":"3","now":"9","result":"1","success":true,"typed":typed,"artifacts":if artifacts {vec!["1"]} else {vec![]},"requested":[]}));
                            }
                        }
                    }
                }
            }
            for (current, token, now) in [("3", "3", "9"), ("2", "4", "9"), ("2", "3", "10")] {
                cases.push(json!({"job":job("leased",true,false,None,false),"worker":"1","currentIncarnation":current,"incarnation":"2","token":token,"now":now,"result":"1","success":true,"typed":false,"artifacts":[],"requested":[]}));
            }
            cases
        }
        "decideAckStopped" => {
            let mut cases = Vec::new();
            for status in statuses() {
                for stopped in [false, true] {
                    for archived in [false, true] {
                        cases.push(json!({"job":job(status,true,stopped,None,archived),"worker":"1","currentIncarnation":"2","incarnation":"2","token":"3"}));
                    }
                }
            }
            for n in 0..40 {
                for stopped in [false, true] {
                    let mut j = job("cancelled", true, stopped, None, false);
                    j["id"] = json!(["1", n.to_string()]);
                    cases.push(json!({"job":j,"worker":"1","currentIncarnation":"2","incarnation":"2","token":"3"}));
                }
            }
            for (current, token) in [("3", "3"), ("2", "4")] {
                cases.push(json!({"job":job("cancelled",true,false,None,false),"worker":"1","currentIncarnation":current,"incarnation":"2","token":token}));
            }
            cases
        }
        "expireLease" => statuses()
            .into_iter()
            .flat_map(|s| {
                [false, true].into_iter().flat_map(move |l| {
                    [9, 10, 11]
                        .into_iter()
                        .map(move |n| json!({"job":job(s,l,false,None,false),"now":n.to_string()}))
                })
            })
            .collect(),
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    let j = (
        0usize..6,
        any::<bool>(),
        any::<bool>(),
        prop::option::of(0u8..5),
        any::<bool>(),
    )
        .prop_map(|(s, l, t, r, a)| job(statuses()[s], l, t, r, a));
    match function {
 "provesCancellationStopped" => Some((prop::collection::vec(0u8..8, 0..5), prop::collection::vec((0u8..8,0usize..6,any::<bool>(),any::<bool>()), 0..5)).prop_map(|(expected, jobs)| json!({"expected":expected.into_iter().map(|n|json!(["1",n.to_string()])).collect::<Vec<_>>(),"ownedJobs":jobs.into_iter().map(|(id,s,l,t)|{let mut j=job(statuses()[s],l,t,None,false);j["id"]=json!(["1",id.to_string()]);j}).collect::<Vec<_>>()})).boxed()),
 "isTerminal" => Some((0usize..6).prop_map(|s|json!({"_a":variant(statuses()[s])})).boxed()),
 "cancelJob"|"selectForArchiveEligible"=>Some(j.prop_map(|j|json!({"job":j})).boxed()),
 "expireLease"=>Some((j,0u8..20).prop_map(|(j,n)|json!({"job":j,"now":n.to_string()})).boxed()),
 "decideAckStopped"=>Some(prop_oneof![
     4 => (any::<bool>(), 0u8..100).prop_map(|(stopped, id)| { let mut j = job("cancelled", true, stopped, None, false); j["id"] = json!(["1",id.to_string()]); json!({"job":j,"worker":"1","currentIncarnation":"2","incarnation":"2","token":"3"}) }),
     1 => (j,0u8..4,0u8..4,0u8..4,0u8..5).prop_map(|(j,w,c,i,t)|json!({"job":j,"worker":w.to_string(),"currentIncarnation":c.to_string(),"incarnation":i.to_string(),"token":t.to_string()}))
 ].boxed()),
 "decideComplete"=>Some((j,0u8..4,0u8..4,0u8..4,0u8..5,0u8..20,0u8..5,any::<bool>(),any::<bool>(),any::<bool>()).prop_map(|(j,w,c,i,t,n,r,s,typed,a)|{let artifacts = if a && j["result"].is_null() {vec!["1"]} else {vec![]}; json!({"job":j,"worker":w.to_string(),"currentIncarnation":c.to_string(),"incarnation":i.to_string(),"token":t.to_string(),"now":n.to_string(),"result":r.to_string(),"success":s,"typed":typed,"artifacts":artifacts,"requested":[]})}).boxed()),
 _=>None
 }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "isTerminal").then_some(6)
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    (function == "isTerminal").then(|| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Core.DistributedLeaseFence",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
