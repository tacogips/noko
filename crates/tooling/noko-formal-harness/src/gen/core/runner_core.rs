use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "resolveOutcomeRace" => (0..16).map(|n| json!({"parentCancelled":n & 1 != 0,"supervisorExpired":n & 2 != 0,"normalCompleted":n & 4 != 0,"watchdogClaimed":n & 8 != 0})).collect(),
        "effectiveBudget" => [0u64,1,4096].into_iter().flat_map(|n| [0u64,1,4096].into_iter().map(move |m| json!({"cliMaxSteps":null,"stepCount":n.to_string(),"maxLoop":m.to_string()}))).collect(),
        "preferCandidate" => [0u64, 4095, 4096, 8192].into_iter().flat_map(|n| [4096u64, 8192].into_iter().map(move |m| json!({"excess":"3840","current":m.to_string(),"candidate":n.to_string()}))).collect(),
        "spillStep" => vec![json!({"budget":"0","totalBytes":"4096","candidates":[]}),json!({"budget":"10","totalBytes":"9000","candidates":["4095","4096","8192"]})],
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "resolveOutcomeRace" => Some((any::<bool>(),any::<bool>(),any::<bool>(),any::<bool>()).prop_map(|(a,b,c,d)| json!({"parentCancelled":a,"supervisorExpired":b,"normalCompleted":c,"watchdogClaimed":d})).boxed()),
        "effectiveBudget" => Some((prop::option::of(0u64..1_000_000),0u64..1_000_000,0u64..1_000_000).prop_map(|(cli,n,m)| json!({"cliMaxSteps":cli.map(|x|x.to_string()),"stepCount":n.to_string(),"maxLoop":m.to_string()})).boxed()),
        "preferCandidate" => Some((0u64..20000,prop::option::of(4096u64..20000),0u64..20000).prop_map(|(e,c,n)| json!({"excess":e.to_string(),"current":c.map(|x|x.to_string()),"candidate":n.to_string()})).boxed()),
        "spillStep" => Some((0u64..20000,0u64..40000,prop::collection::vec(0u64..20000,0..8)).prop_map(|(b,t,cs)| json!({"budget":b.to_string(),"totalBytes":t.to_string(),"candidates":cs.into_iter().map(|x|x.to_string()).collect::<Vec<_>>()})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "resolveOutcomeRace").then_some(16)
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    (function == "resolveOutcomeRace").then(|| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Core.RunnerCore",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
