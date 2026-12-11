//! Boundary vectors for OpenRouter decision primitives.
use proptest::prelude::*;
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "validRequest" | "evaluate" => {
            let question = json!({"kind":"noul","fields":{"instructions":true,"criteria":false}});
            let base = json!({"family":{"kind":"other","fields":{}},"questions":[["q",question]],"nodes":[],"assets":[]});
            let mut requests = vec![base.clone()];
            for length in [0, 1, 64, 65] { let mut r = base.clone(); r["questions"][0][0] = json!("x".repeat(length)); requests.push(r); }
            for depth in [63, 64, 65] { let mut r = base.clone(); r["nodes"] = json!([{"depth":depth.to_string(),"imageUrl":false,"reference":null}]); requests.push(r); }
            let mut duplicate = base.clone(); duplicate["questions"] = json!([["q",question],["q",question]]); requests.push(duplicate);
            let mut asset = base.clone(); asset["assets"] = json!(["asset"]); requests.push(asset);
            let mut partial = base.clone(); partial["assets"] = json!(["asset"]); partial["nodes"] = json!([{"depth":"2","imageUrl":false,"reference":"asset suffix"}]); requests.push(partial);
            let mut image = base.clone(); image["family"] = json!({"kind":"perplexity","fields":{}}); image["nodes"] = json!([{"depth":"2","imageUrl":true,"reference":null}]); requests.push(image);
            let mut boxed = base.clone(); boxed["family"] = json!({"kind":"perplexity","fields":{}}); boxed["questions"][0][1] = json!({"kind":"box","fields":{}}); requests.push(boxed);
            if function == "validRequest" { requests.into_iter().map(|r| json!({"request":r})).collect() } else {
                let mut result: Vec<Value> = requests.into_iter().map(|r| { let key = r["questions"][0][0].clone(); json!({"request":r,"answers":[[key,{"kind":"noul","fields":{"value":"500000"}}]]}) }).collect();
                result.push(json!({"request":base,"answers":[["q",{"kind":"refusal","fields":{}}]]}));
                let mut mixed = base.clone(); mixed["questions"] = json!([["a",question],["b",question]]);
                result.push(json!({"request":mixed,"answers":[["a",{"kind":"noul","fields":{"value":"500000"}}],["b",{"kind":"refusal","fields":{}}]]})); result
            }
        },
        "validAnswer" => {
            let mut cases = Vec::new();
            for score in [0, 1_000_000, 1_000_001] {
                cases.push(json!({"question":{"kind":"score","fields":{"criteria":["a","b"]}},"answer":{"kind":"score","fields":{"value":score.to_string(),"probabilities":null,"legend":null}}}));
            }
            for sum in [989_998, 989_999, 1_000_000, 1_010_001, 1_010_002] {
                cases.push(json!({"question":{"kind":"choice","fields":{"criteria":["a","b"]}},"answer":{"kind":"choice","fields":{"selected":"a","probabilities":[["a","500000"],["b",(sum-500_000).to_string()]]}}}));
            }
            cases.push(json!({"question":{"kind":"choice","fields":{"criteria":["a","b"]}},"answer":{"kind":"choice","fields":{"selected":"a","probabilities":[["a","500000"],["a","500000"]]}}}));
            cases
        },
        "retryClass" => (100..=599).map(|n| json!({"status":n.to_string()})).collect(),
        "validKey" => [0, 1, 64, 65].into_iter().map(|n| json!({"key":"a".repeat(n)})).chain([json!({"key":"bad key"})]).collect(),
        "validSpan" => (0..=3).flat_map(|start| (0..=3).map(move |stop| json!({"start":start.to_string(),"stop":stop.to_string(),"state":"éa"}))).collect(),
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "validRequest" | "evaluate" => {
            let evaluate = function == "evaluate";
            Some(any::<u32>().prop_map(move |n| {
                let key = format!("q{n}");
                let request = json!({"family":{"kind":"other","fields":{}},"questions":[[key,{"kind":"noul","fields":{"instructions":true,"criteria":false}}]],"nodes":[],"assets":[]});
                if evaluate { json!({"request":request,"answers":[[key,{"kind":"noul","fields":{"value":"500000"}}]]}) } else { json!({"request":request}) }
            }).boxed())
        }
        "validAnswer" => Some((-1_000_000i64..2_000_001).prop_map(|n| json!({"question":{"kind":"score","fields":{"criteria":["a","b"]}},"answer":{"kind":"score","fields":{"value":n.to_string(),"probabilities":null,"legend":null}}})).boxed()),
        "validKey" => Some(any::<u32>().prop_map(|n| json!({"key":format!("q{n}")})).boxed()),
        "validSpan" => Some((any::<u16>(), any::<u16>()).prop_map(|(start, stop)| json!({"state":"éa","start":start.to_string(),"stop":stop.to_string()})).boxed()),
        "retryClass" => Some((0u16..=u16::MAX).prop_map(|status| json!({"status":status.to_string()})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(_function: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_function: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Agents.OpenRouterDecisions",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
