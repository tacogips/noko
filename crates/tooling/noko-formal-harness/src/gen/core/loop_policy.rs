use proptest::prelude::*;
use serde_json::{Value, json};
pub fn boundaries(_: &str) -> Vec<Value> {
    Vec::new()
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
 "matchesProcessToken" => Some(("[a-zA-Z0-9_]{0,8}","[a-zA-Z0-9_ ;&|()]{0,30}").prop_map(|(target,cmd)|json!({"target":target,"cmd":cmd})).boxed()),
 "effectiveConvergencePolicy" => Some((any::<bool>(),proptest::option::of(any::<bool>()),any::<bool>(),0u16..1000,0u16..1000).prop_map(|(l,e,d,v,r)|json!({"hasLoopBlock":l,"authoredEnabled":e,"disableDefault":d,"authoredMaxVisits":v.to_string(),"authoredMaxRepeated":r.to_string()})).boxed()),
 "checkBudget" => Some((proptest::option::of(0u8..20),proptest::option::of(0u8..20),proptest::option::of(0u8..20),proptest::option::of(0u8..20),proptest::option::of(0u8..20),0u8..20).prop_map(|(a,b,c,d,attempts,n)|json!({"cfg":{"maxTotalTokens":a.map(|x|x.to_string()),"maxWallClockMs":b.map(|x|x.to_string()),"maxSessionAttempts":attempts.map(|x|x.to_string())},"usage":{"totalTokens":c.map(|x|x.to_string()),"wallClockMs":d.map(|x|x.to_string()),"attemptNumber":n.to_string()}})).boxed()),
 "recordBudgetCheck" => Some((any::<bool>(),proptest::sample::select(vec!["none","tokensExceeded","wallClockExceeded","attemptsExceeded"])).prop_map(|(emitted,k)|json!({"st":{"emitted":emitted},"v":{"kind":k,"fields":{}}})).boxed()), _=>None}
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "recordBudgetCheck").then_some(8)
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    (function == "recordBudgetCheck").then(|| {
        [false, true]
            .into_iter()
            .flat_map(|emitted| {
                [
                    "none",
                    "tokensExceeded",
                    "wallClockExceeded",
                    "attemptsExceeded",
                ]
                .into_iter()
                .map(move |k| json!({"st":{"emitted":emitted},"v":{"kind":k,"fields":{}}}))
            })
            .collect()
    })
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Core.LoopPolicy",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
