//! Reproducible inputs within the HTTP status and transport domain.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
const STAGES: [&str; 7] = [
    "none",
    "dns",
    "connect",
    "tls",
    "requestWriting",
    "requestWritten",
    "response",
];
fn event(n: u8, flag: bool) -> Value {
    match n % 12 {
        0 => json!({"kind":"attemptStart"}),
        1 => json!({"kind":"dnsStart"}),
        2 => json!({"kind":"dnsDone","ok":flag}),
        3 => json!({"kind":"connectStart"}),
        4 => json!({"kind":"connectDone","ok":flag}),
        5 => json!({"kind":"tlsStart"}),
        6 => json!({"kind":"tlsDone"}),
        7 => json!({"kind":"tlsFailed"}),
        8 => json!({"kind":"connHandedOver","reused":flag}),
        9 => json!({"kind":"wroteHeaders"}),
        10 => json!({"kind":"wroteRequest","ok":flag}),
        _ => json!({"kind":"gotFirstResponseByte"}),
    }
}
fn tracker(n: u64) -> Value {
    json!({"cur":{"stage":STAGES[(n as usize)%7],"reused":n&8!=0},"best":STAGES[((n>>4) as usize)%7],"preCanceled":n&128!=0,"observerAttached":n&256!=0,"everHandedOver":n&512!=0,"preHandoffFailureObserved":n&1024!=0,"https":n&2048!=0})
}
fn failure(n: u64) -> Value {
    json!({"stage":STAGES[(n as usize)%7],"lastStage":STAGES[((n>>4) as usize)%7],"bytesWritten":n&128!=0,"reused":n&256!=0,"status":if n&512!=0 {Some(((n>>10) as u16).to_string())} else {None}})
}
fn build(function: &str, n: u64) -> Value {
    match function {
        "Stage.max" | "minStage" => {
            json!({"a":STAGES[(n as usize)%7],"b":STAGES[((n/7) as usize)%7]})
        }
        "Failure.outcome" | "Failure.notDispatched" => json!({"f":failure(n)}),
        "writeRetryDecision" => json!({"f":failure(n),"safeMethod":n&1024!=0}),
        "Tracker.step" => json!({"t":tracker(n),"e":event((n>>12) as u8,n&8192!=0)}),
        "Tracker.run" => {
            json!({"t":tracker(n),"events":[event((n>>12) as u8,n&8192!=0),event((n>>20) as u8,n&16384!=0)]})
        }
        "classify" => {
            json!({"t":tracker(n),"resp":if n&4096!=0 {Some(((n>>16) as u16).to_string())} else {None},"err":if n&8192!=0 {Some(json!({"isContext":n&16384!=0,"isDNS":n&32768!=0}))} else {None}})
        }
        "stripRedirectHeaders" => {
            let sensitive = if n & 1 == 0 {
                vec!["x-token", "authorization"]
            } else {
                vec!["accept"]
            };
            let headers = if n & 2 == 0 {
                vec![
                    ["authorization", "secret"],
                    ["accept", "json"],
                    ["x-token", "test"],
                ]
            } else {
                vec![["accept", "json"], ["x-extra", "test"]]
            };
            let mut headers: Vec<[String; 2]> = headers
                .into_iter()
                .map(|[name, value]| [name.to_owned(), value.to_owned()])
                .collect();
            headers.push([format!("x-{n}"), "test".to_owned()]);
            json!({"sensitive":sensitive,"headers":headers})
        }
        "refuseRedirects" | "followRedirects" | "allowHosts" => {
            let status = [301, 302, 303, 307, 308, 200, 404, 500][((n >> 16) % 8) as usize];
            let req = json!({"originHost":"a.example","scheme":if n&1==0 {"https"} else {"http"},"hasUserinfo":n&2!=0,"targetHost":if n&4==0 {"a.example"} else {"b.example"},"status":status.to_string(),"carriesBody":n&8!=0,"hopCount":((n>>4)%16).to_string(),"headers":[["authorization","secret"],["accept","json"],["x-token","test"]]});
            let hosts = match (n >> 8) % 4 {
                0 => vec![],
                1 => vec!["a.example"],
                2 => vec!["b.example"],
                _ => vec!["a.example", "b.example"],
            };
            match function {
                "refuseRedirects" => json!({"req":req}),
                "allowHosts" => json!({"req":req,"hosts":hosts}),
                _ => {
                    json!({"req":req,"rules":{"hosts":hosts,"sameHostOnly":n&1024!=0,"keepCredentialsOnSameHost":n&2048!=0,"resendBody":n&4096!=0,"sensitiveHeaders":if n & 8192 == 0 { vec![] } else { vec!["x-token"] },"maxRedirects":((n>>20)%16).to_string()}})
                }
            }
        }
        _ => Value::Null,
    }
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "Stage.max" | "minStage" => (0..49).map(|n| build(function, n)).collect(),
        "Failure.outcome"
        | "Failure.notDispatched"
        | "writeRetryDecision"
        | "Tracker.step"
        | "Tracker.run"
        | "classify"
        | "stripRedirectHeaders"
        | "refuseRedirects"
        | "followRedirects"
        | "allowHosts" => [0, 1, u64::MAX]
            .into_iter()
            .map(|n| build(function, n))
            .collect(),
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "Stage.max"
        | "minStage"
        | "Failure.outcome"
        | "Failure.notDispatched"
        | "writeRetryDecision"
        | "Tracker.step"
        | "Tracker.run"
        | "classify"
        | "stripRedirectHeaders"
        | "refuseRedirects"
        | "followRedirects"
        | "allowHosts" => {
            let f = function.to_owned();
            Some(any::<u64>().prop_map(move |n| build(&f, n)).boxed())
        }
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "Stage.max" | "minStage" => Some(49),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Foundation.Httpx",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
