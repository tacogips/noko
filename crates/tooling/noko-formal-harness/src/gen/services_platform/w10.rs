use proptest::prelude::*;
use serde_json::{Value, json};
fn boundaries(_: &str) -> Vec<Value> {
    Vec::new()
}
fn size(_: &str) -> Option<usize> {
    None
}
fn domain(_: &str) -> Option<Vec<Value>> {
    None
}
fn tui_domain(function: &str) -> Option<Vec<Value>> {
    (function == "intersectCaps").then(|| (0u8..64).map(|mask| {
        let caps = |shift: u8| json!({"allowWorkspaceWrite": mask & (1 << shift) != 0, "allowNetwork": mask & (2 << shift) != 0, "allowMutatingPlugins": mask & (4 << shift) != 0});
        json!({"ceiling":caps(0),"requested":caps(3)})
    }).collect())
}
fn tui_boundaries(function: &str) -> Vec<Value> {
    tui_domain(function).unwrap_or_default()
}
fn tui_size(function: &str) -> Option<usize> {
    (function == "intersectCaps").then_some(64)
}
fn pool_strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<Value>> {
    match function {
        // Lean accepts zero slots; Rust rejects zero, so replay only their shared domain.
        "resolveEffectiveMaxSlots" => Some((1u16..128, 1u16..128, any::<bool>(), any::<bool>()).prop_map(|(a,b,c,d)| json!({"hostMax":a.to_string(),"requestedMax":b.to_string(),"hostProfile":if c {"economy"} else {"throughput"},"requestProfile":if d {"economy"} else {"throughput"}})).boxed()),
        _ => None,
    }
}
fn tui_strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<Value>> {
    match function {
        "intersectCaps" => Some((any::<bool>(), any::<bool>(), any::<bool>(), any::<bool>(), any::<bool>(), any::<bool>()).prop_map(|(a,b,c,d,e,f)| json!({"ceiling":{"allowWorkspaceWrite":a,"allowNetwork":b,"allowMutatingPlugins":c},"requested":{"allowWorkspaceWrite":d,"allowNetwork":e,"allowMutatingPlugins":f}})).boxed()),
        _ => None,
    }
}
pub(crate) const POOL: super::super::Generator = super::super::Generator {
    module: "Services.AutonomousTaskPool",
    boundaries,
    strategy: pool_strategy,
    exhaustive_domain_size: size,
    exhaustive_domain: domain,
};
pub(crate) const TUI: super::super::Generator = super::super::Generator {
    module: "Services.TuiBotOrchestrator",
    boundaries: tui_boundaries,
    strategy: tui_strategy,
    exhaustive_domain_size: tui_size,
    exhaustive_domain: tui_domain,
};
