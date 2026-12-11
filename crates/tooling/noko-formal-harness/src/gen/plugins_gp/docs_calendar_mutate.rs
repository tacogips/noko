//! Inputs for calendar token selection.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "uploadChunkStep" {
        let url = json!({"scheme":"https","host":"upload.googleapis.com","hasPort":false,"hasUserinfo":false,"hasFragment":false});
        let mut cases = Vec::new();
        for total in 2..=258u64 {
            for range in [
                json!({"kind":"absent","fields":{}}),
                json!({"kind":"present","fields":{"lastByte":(total - 1).to_string()}}),
                json!({"kind":"present","fields":{"lastByte":total.to_string()}}),
            ] {
                cases.push(json!({"sessionUrl":url,"st":{"offset":"0","total":total.to_string(),"stalledCount":"0"},"chunkEnd":total.to_string(),"resp":{"kind":"http308","fields":{"location":null,"range":range}}}));
            }
        }
        cases
    } else if function == "docAllows" {
        ["reader", "writer"]
            .into_iter()
            .flat_map(|role| {
                ["metaCmd", "readCmd", "writeCmd"]
                    .into_iter()
                    .map(move |command| {
                        json!({
                            "a":{"kind":role,"fields":{}}, "b":{"kind":command,"fields":{}}
                        })
                    })
            })
            .collect()
    } else if function == "validUploadUrl" {
        let mut cases = Vec::new();
        for scheme in ["https", "http"] {
            for host in [
                "www.googleapis.com",
                "upload.googleapis.com",
                "drive.googleapis.com",
                "googleapis.com.evil",
                "xn--e1afmkfd.xn--p1ai",
            ] {
                for port in [false, true] {
                    for user in [false, true] {
                        for fragment in [false, true] {
                            cases.push(json!({"u":{"scheme":scheme,"host":host,"hasPort":port,"hasUserinfo":user,"hasFragment":fragment}}));
                        }
                    }
                }
            }
        }
        cases
    } else if function == "calModeAllowsRaw" {
        boundaries("rawApiTokenUse").into_iter().flat_map(|v| ["reader","writer"].into_iter().map(move |mode| json!({"mode":{"kind":mode,"fields":{}},"method":v["a"],"access":v["b"]}))).collect()
    } else if function == "rawApiTokenUse" {
        ["get", "post", "put", "patch", "delete"]
            .into_iter()
            .flat_map(|a| {
                ["auto", "read", "write"]
                    .into_iter()
                    .map(move |b| json!({"a":{"kind":a,"fields":{}},"b":{"kind":b,"fields":{}}}))
            })
            .collect()
    } else if function == "calWriteRetry" {
        let mut cases = Vec::new();
        for status in [
            200, 399, 400, 401, 403, 404, 410, 429, 499, 500, 599, 600, 799,
        ] {
            for rate in [false, true] {
                for (attempt, max) in [
                    (0, 0),
                    (0, 1),
                    (1, 1),
                    (2, 1),
                    (4, 5),
                    (5, 5),
                    (5, 6),
                    (6, 7),
                ] {
                    for retry_after in [None, Some(0), Some(60), Some(61), Some(3600)] {
                        cases.push(cal_args(status, rate, attempt, max, retry_after));
                    }
                }
            }
        }
        for stage in ["dns", "connect"] {
            for cause in [
                "noSuchHost",
                "dnsTemporary",
                "connectionRefused",
                "networkUnreachable",
                "canceled",
                "timeout",
                "reset",
                "other",
            ] {
                for bytes in [false, true] {
                    for (attempt, max) in [(0, 0), (0, 1), (1, 1), (5, 6)] {
                        for retry_after in [None, Some(61)] {
                            let mut v = cal_args(200, false, attempt, max, retry_after);
                            v["f"] = json!({"stage":{"kind":stage,"fields":{}},"lastStage":{"kind":stage,"fields":{}},"bytesWritten":bytes,"reused":false,"status":null});
                            v["cause"] = json!({"kind":cause,"fields":{}});
                            cases.push(v);
                        }
                    }
                }
            }
        }
        cases
    } else if function == "analyticsMapFailure" {
        let mut cases = Vec::new();
        for is_get in [false, true] {
            for did_refresh in [false, true] {
                for outcome in ["notDispatched", "rejected", "unknown"] {
                    for status in [
                        None,
                        Some(199u16),
                        Some(200),
                        Some(299),
                        Some(300),
                        Some(400),
                        Some(401),
                        Some(403),
                        Some(404),
                        Some(409),
                        Some(422),
                        Some(429),
                        Some(500),
                        Some(600),
                    ] {
                        for state in [
                            "complete",
                            "incompleteSinkIO",
                            "incompleteCancelled",
                            "incompleteBodyIO",
                        ] {
                            cases.push(json!({"isGet":is_get,"didRefresh":did_refresh,"dispatchOutcome":{"kind":outcome,"fields":{}},"httpStatus":status.map(|s| s.to_string()),"responseState":{"kind":state,"fields":{}}}));
                        }
                    }
                }
            }
        }
        cases
    } else {
        vec![]
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if function == "uploadChunkStep"
        || function == "docAllows"
        || function == "validUploadUrl"
        || function == "rawApiTokenUse"
        || function == "calModeAllowsRaw"
    {
        Some(proptest::sample::select(boundaries(function)).boxed())
    } else if function == "calWriteRetry" {
        Some(
            (200u16..800, any::<bool>(), 0u8..8, 0u8..8, prop::option::of(0u64..120), 0usize..3, 0usize..8, any::<bool>())
                .prop_map(|(s, r, a, m, retry, stage, cause, bytes)| {
                    let mut v = cal_args(s, r, a, m, retry);
                    if stage != 0 {
                        let stage = ["response", "dns", "connect"][stage];
                        let cause = ["noSuchHost", "dnsTemporary", "connectionRefused", "networkUnreachable", "canceled", "timeout", "reset", "other"][cause];
                        v["f"] = json!({"stage":{"kind":stage,"fields":{}},"lastStage":{"kind":stage,"fields":{}},"bytesWritten":bytes,"reused":false,"status":null});
                        v["cause"] = json!({"kind":cause,"fields":{}});
                    }
                    v
                })
                .boxed(),
        )
    } else if function == "analyticsMapFailure" {
        Some((any::<bool>(),any::<bool>(),0usize..3,0usize..14,0usize..4).prop_map(|(get,refresh,o,s,r)| { let outcomes = ["notDispatched","rejected","unknown"]; let statuses = [None,Some(199u16),Some(200),Some(299),Some(300),Some(400),Some(401),Some(403),Some(404),Some(409),Some(422),Some(429),Some(500),Some(600)]; let states = ["complete","incompleteSinkIO","incompleteCancelled","incompleteBodyIO"]; json!({"isGet":get,"didRefresh":refresh,"dispatchOutcome":{"kind":outcomes[o],"fields":{}},"httpStatus":statuses[s].map(|x| x.to_string()),"responseState":{"kind":states[r],"fields":{}}}) }).boxed())
    } else {
        None
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    if function == "docAllows" {
        Some(6)
    } else if function == "validUploadUrl" {
        Some(80)
    } else if function == "analyticsMapFailure" {
        Some(672)
    } else if function == "calModeAllowsRaw" {
        Some(30)
    } else if function == "rawApiTokenUse" {
        Some(15)
    } else {
        None
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Google.DocsCalendarMutate",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};

fn cal_args(status: u16, rate: bool, attempt: u8, max: u8, retry_after: Option<u64>) -> Value {
    json!({"f":{"stage":{"kind":"response","fields":{}},"lastStage":{"kind":"response","fields":{}},"bytesWritten":false,"reused":false,"status":status.to_string()},"cause":{"kind":"other","fields":{}},"isRateLimit403":rate,"retryAfterSec":retry_after.map(|v| v.to_string()),"attempt":attempt.to_string(),"maxRetries":max.to_string()})
}
