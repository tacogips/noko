//! Inputs restricted to values represented by both session-store models.
use proptest::prelude::*;
use serde_json::{Value, json};
fn variant(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
fn snap(status: usize, failure: usize, time: u8) -> Value {
    let statuses = [
        "created",
        "running",
        "suspended",
        "completed",
        "failed",
        "cancelled",
    ];
    let failures = [
        Value::Null,
        variant("stalled"),
        variant("cancelled"),
        variant("other"),
    ];
    json!({"status":variant(statuses[status]),"failureKind":failures[failure],"updatedAt":time.to_string()})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "currentGeneration" | "registeredSources" => vec![json!({})],
        // The adapter's finite domain covers orphan sidecars without authority.
        // Lean examples outside this domain are excluded during generation.
        "reopenOrphanSidecars" => (1..4).flat_map(|sidecars| (0..64).map(move |flags| json!({
            "exclusiveDirectoryControl": false,
            "holdsLock": flags & 1 != 0,
            "privateRoot": flags & 2 != 0,
            "sidecarsVerified": flags & 4 != 0,
            "files": {"mainDbPresent": false, "walPresent": sidecars & 1 != 0, "shmPresent": sidecars & 2 != 0, "walCommittedIntact": false},
            "faults": {"mainUnlinkFails": flags & 8 != 0, "walUnlinkFails": flags & 16 != 0, "shmUnlinkFails": flags & 32 != 0}
        }))).collect(),
        "canCreateFreshStore" => (0..4).map(|n| json!({"f":{"mainDbPresent":false,"walPresent":n & 1 != 0,"shmPresent":n & 2 != 0,"walCommittedIntact":false}})).collect(),
        "SessionStatus.isTerminal" => [
            "created",
            "running",
            "suspended",
            "completed",
            "failed",
            "cancelled",
        ]
        .iter()
        .map(|s| json!({"_a":variant(s)}))
        .collect(),
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
 "currentGeneration"|"registeredSources"|"SessionStatus.isTerminal"|"canCreateFreshStore"|"reopenOrphanSidecars"=>Some(proptest::sample::select(boundaries(function)).boxed()),
 "hasCompletePath"=>Some((0u8..24,0u8..24,proptest::collection::vec(0u8..24,0..24)).prop_map(|(a,b,s)|json!({"stamped":a.to_string(),"target":b.to_string(),"sources":s.iter().map(u8::to_string).collect::<Vec<_>>()})).boxed()),
 "decideDiscard"=>Some((any::<bool>(),0u8..32,any::<bool>(),any::<bool>()).prop_map(|(w,n,h,l)|json!({"writable":w,"stamped":n.to_string(),"sources":["2","3","9","10","11","12","13","14"],"hasDefinitionHeads":h,"hasQualifyingLegacyTable":l})).boxed()),
 "decideTerminalWrite"=>Some((any::<bool>(),any::<bool>(),0usize..6,0usize..4,0u8..10,0usize..6,0usize..4,0u8..10,any::<bool>(),any::<bool>(),any::<bool>()).prop_map(|(a,has,s,f,t,i,g,u,c,h,x)|json!({"hasAttempt":a,"stored":if has {snap(s,f,t)}else{Value::Null},"incoming":snap(i,g,u),"pendingCancel":c,"pendingHandover":h,"isCancellation":x})).boxed()),
 "decideFamilyDeletion"=>Some((proptest::collection::vec(0u8..8,0..5),proptest::collection::vec((0u8..8,any::<bool>(),any::<bool>(),proptest::collection::vec(0u8..8,0..4)),0..6)).prop_map(|(family,rows)|json!({"family":family.iter().map(u8::to_string).collect::<Vec<_>>(),"tbl":rows.into_iter().map(|(id,r,p,refs)|json!([id.to_string(),{"running":r,"pinned":p,"references":refs.iter().map(u8::to_string).collect::<Vec<_>>()}])).collect::<Vec<_>>()})).boxed()),
 _=>None}
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "currentGeneration" | "registeredSources" => Some(1),
        "canCreateFreshStore" => Some(4),
        "reopenOrphanSidecars" => Some(192),
        "SessionStatus.isTerminal" => Some(6),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Core.SessionStore",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
