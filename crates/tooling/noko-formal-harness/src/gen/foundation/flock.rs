//! Valid path-keyed lock registry inputs.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn registry() -> BoxedStrategy<Value> {
    prop::collection::vec((0u8..4,any::<bool>(),prop::collection::btree_map(0u8..5,1u8..5,1..4)),0..4).prop_map(|entries|{let mut keys=std::collections::BTreeSet::new();let mut out=Vec::new();for (k,shared,holders) in entries {if !keys.insert(k){continue} let hs:Vec<Value>=holders.into_iter().take(if shared {4}else{1}).map(|(h,d)|json!({"holder":h.to_string(),"depth":d.to_string()})).collect();out.push(json!([format!("k{k}"),{"mode":if shared {"shared"} else {"exclusive"},"osLocked":true,"holders":hs}]));}json!(out)}).boxed()
}
pub fn boundaries(f: &str) -> Vec<Value> {
    match f {
        "acquire" => vec![json!({"reg":[],"key":"k0","holder":"0","mode":"exclusive"})],
        "release" => vec![json!({"reg":[],"key":"k0","holder":"0"})],
        "registryReleaseActions" => vec![json!({"reg":[],"key":"k0","order":[]})],
        _ => vec![],
    }
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    match f {"acquire"=>Some((registry(),0u8..5,0u8..6,any::<bool>()).prop_map(|(reg,k,h,m)|json!({"reg":reg,"key":format!("k{k}"),"holder":h.to_string(),"mode":if m {"shared"}else{"exclusive"}})).boxed()),"release"=>Some((registry(),0u8..5,0u8..6).prop_map(|(reg,k,h)|json!({"reg":reg,"key":format!("k{k}"),"holder":h.to_string()})).boxed()),"registryReleaseActions"=>Some((registry(),0u8..5,prop::collection::vec(0u8..6,0..12)).prop_map(|(reg,k,order)|json!({"reg":reg,"key":format!("k{k}"),"order":order.into_iter().map(|h|h.to_string()).collect::<Vec<_>>()})).boxed()),_=>None}
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Foundation.Flock",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
