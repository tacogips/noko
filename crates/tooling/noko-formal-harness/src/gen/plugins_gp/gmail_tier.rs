//! Inputs for Gmail authorization, preflight, and mutation decisions.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
const MODES: [&str; 5] = ["reader", "draft", "sender", "threads", "messageBox"];
const OPS: [&str; 6] = [
    "readQuery",
    "collectDigest",
    "draftMut",
    "sendMut",
    "mailboxMut",
    "ingestMut",
];
fn v(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
fn mutation(
    status: Option<u16>,
    stage: &str,
    cause: &str,
    written: bool,
    rate: bool,
    after: Option<u8>,
    budget: (u8, u8),
) -> Value {
    json!({"f":{"stage":stage,"lastStage":stage,"bytesWritten":written,"reused":false,"status":status.map(|n|n.to_string())},"cause":v(cause),"isRateLimit403":rate,"retryAfterSec":after.map(|n|n.to_string()),"attempt":budget.0.to_string(),"maxRetries":budget.1.to_string()})
}
pub fn boundaries(f: &str) -> Vec<Value> {
    match f {
"modeAllows"=>MODES.iter().flat_map(|m|OPS.iter().map(move |o|json!({"m":v(m),"op":v(o)}))).collect(),
"PreflightOutcome.exitCode"=>["ok","validationError","capabilityDenied","resourceLimit"].iter().map(|x|json!({"a":v(x)})).collect(),
"preflightDecision"=>(0..250).map(|i|json!({"syntaxValid":i%2==0,"mode":v(MODES[i%5]),"rootOps":[v(OPS[i%6]),v(OPS[(i/6)%6])],"estimatedRequests":(900 + i).to_string()})).collect(),
"recoverTxn" => ["replace", "revoke"].iter().flat_map(|op| ["idle", "staged", "journaled", "applied", "cleaned"].iter().flat_map(move |phase| ["old", "new", "absent"].iter().flat_map(move |live| [None, Some("old"), Some("new"), Some("absent")].iter().map(move |backup| json!({"s":{"op":v(op),"phase":v(phase),"live":v(live),"backup":backup.map(v)}}))))).collect(),
"mutationRetryDecision" => {
    let mut cases: Vec<_> = (200..800).map(|s| mutation(Some(s), "response", "other", false, false, None, (0, 3))).collect();
    for stage in ["none", "dns", "connect", "tls", "requestWriting", "requestWritten", "response"] {
        for cause in ["noSuchHost", "dnsTemporary", "connectionRefused", "networkUnreachable", "canceled", "timeout", "reset", "other"] {
            for written in [false, true] {
                for rate in [false, true] {
                    for after in [None, Some(60), Some(61)] {
                        for attempt in [2, 3] {
                            for status in [None, Some(403)] {
                                cases.push(mutation(status, stage, cause, written, rate, after, (attempt, 3)));
                            }
                        }
                    }
                }
            }
        }
    }
    cases
},_=>vec![]}
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f {
"modeAllows"|"PreflightOutcome.exitCode"|"recoverTxn"=>Some(proptest::sample::select(boundaries(f)).boxed()),
"preflightDecision"=>Some((any::<bool>(),0usize..5,proptest::collection::vec(0usize..6,0..6),0usize..2000).prop_map(|(s,m,ops,n)|json!({"syntaxValid":s,"mode":v(MODES[m]),"rootOps":ops.into_iter().map(|o|v(OPS[o])).collect::<Vec<_>>(),"estimatedRequests":n.to_string()})).boxed()),
"mutationRetryDecision"=>Some((proptest::option::of(200u16..800),0usize..7,0usize..8,any::<bool>(),any::<bool>(),proptest::option::of(0u8..100),0u8..5,0u8..5).prop_map(|(s,st,c,w,r,a,i,m)|mutation(s,["none","dns","connect","tls","requestWriting","requestWritten","response"][st],["noSuchHost","dnsTemporary","connectionRefused","networkUnreachable","canceled","timeout","reset","other"][c],w,r,a,(i,m))).boxed()),_=>None}
}
pub fn exhaustive_domain_size(f: &str) -> Option<usize> {
    match f {
        "modeAllows" => Some(30),
        "PreflightOutcome.exitCode" => Some(4),
        "recoverTxn" => Some(120),
        _ => None,
    }
}
pub fn exhaustive_domain(f: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(f).map(|_| boundaries(f))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Google.GmailTier",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
