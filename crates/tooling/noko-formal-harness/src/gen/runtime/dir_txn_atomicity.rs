//! Generators for recovery decisions and journal chains.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
const PHASES: &[&str] = &[
    "preparing",
    "prepared",
    "committing",
    "liveMoved",
    "published",
    "committed",
    "failed",
    "recovered",
];
const MUTABLE: &[&str] = &[
    "prepared",
    "movingOriginal",
    "originalBackedUp",
    "publishingReplacement",
    "replacementPublished",
];
const CONSOLIDATION: &[&str] = &[
    "prepared",
    "replacementPublished",
    "retiringSources",
    "committed",
];
fn variant(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
fn flag(n: u64, bit: u32) -> bool {
    n & (1 << bit) != 0
}
fn arg(f: &str, n: u64) -> Value {
    let p = variant(PHASES[(n as usize) % 8]);
    match f {
        "markerOK" => {
            let markers = [
                variant("absent"),
                variant("complete"),
                json!({"kind":"sidecarOnly","fields":{"digestMatchesOwner":true}}),
                json!({"kind":"sidecarOnly","fields":{"digestMatchesOwner":false}}),
                variant("recordOnly"),
                variant("nonRegular"),
            ];
            json!({"terminal":flag(n, 0), "a":markers[((n / 2) % 6) as usize]})
        }
        "TxnPhase.isTerminal" => json!({"a":p}),
        "validateTransition" => json!({"a":p,"a_1":variant(PHASES[((n/8) as usize)%8])}),
        "decideMutableRecovery" => {
            json!({"p":variant(MUTABLE[(n as usize)%5]),"digestMatches":flag(n/5,0),"hadOriginal":flag(n/5,1),"destination":flag(n/5,2),"backup":flag(n/5,3),"replacement":flag(n/5,4)})
        }
        "decideMutableDeletionRecovery" => {
            json!({"p":variant(MUTABLE[(n as usize)%5]),"digestMatches":flag(n/5,0),"original":flag(n/5,1),"backup":flag(n/5,2),"activationRemoved":flag(n/5,3)})
        }
        "decideConsolidationRecovery" => {
            json!({"p":variant(CONSOLIDATION[(n as usize)%4]),"digestMatches":flag(n/4,0),"replacement":flag(n/4,1),"backups":flag(n/4,2)})
        }
        "decideDetachedRecovery" => {
            let s = (n / 8).to_string();
            let stored = if flag(n, 3) {
                Some(if flag(n, 5) {
                    format!("different-{s}")
                } else {
                    s.clone()
                })
            } else {
                None
            };
            json!({"p":p,"stored":stored,"expected":s,"actual":if flag(n,4){(n/8).to_string()}else{format!("x{n}")}})
        }
        "validGenerationChain" => {
            let length = (n % 5 + 1) as usize;
            let mutation = (n / 5) % 8;
            let mut records: Vec<_> = (0..length)
                .map(|i| {
                    let diagnostics: Vec<_> = (0..=i).map(|j| format!("note-{n}-{j}")).collect();
                    json!({"sequence":(i + 1).to_string(),"phase":variant(PHASES[i]),
                    "verification":if i > 0 && flag(n / 40, 0) {Some("verified")}else{None},
                    "diagnostics":diagnostics})
                })
                .collect();
            // Keep three eighths of the corpus valid; mutate exactly one invariant otherwise.
            match mutation {
                3 if length > 1 => records[1]["sequence"] = json!("3"),
                4 if length > 1 => records[1]["phase"] = variant("published"),
                5 if length > 2 => records[2]["verification"] = json!("changed"),
                6 if length > 1 => records[1]["diagnostics"] = json!(["different"]),
                3..=7 => records[0]["sequence"] = json!("2"),
                _ => {}
            }
            json!({"a":records})
        }
        "decideRecovery" => {
            let contents = ["absent", "before", "after", "corrupt"];
            let c = |shift| variant(contents[((n >> shift) as usize) % 4]);
            let m = |shift: u32| match (n >> shift) % 6_u64 {
                0 => variant("absent"),
                1 => variant("complete"),
                2 => json!({"kind":"sidecarOnly","fields":{"digestMatchesOwner":true}}),
                3 => json!({"kind":"sidecarOnly","fields":{"digestMatchesOwner":false}}),
                4 => variant("recordOnly"),
                _ => variant("nonRegular"),
            };
            json!({"p":p,"d":{"live":c(3),"rollback":c(5),"staging":c(7),"stableMarker":m(9),"activeMarker":m(13)}})
        }
        _ => Value::Null,
    }
}
fn size(f: &str) -> Option<usize> {
    match f {
        "markerOK" => Some(12),
        "TxnPhase.isTerminal" => Some(8),
        "validateTransition" => Some(64),
        "decideMutableRecovery" => Some(160),
        "decideMutableDeletionRecovery" => Some(80),
        "decideConsolidationRecovery" => Some(32),
        _ => None,
    }
}
fn recovery_boundaries() -> Vec<Value> {
    let disks = [
        ("preparing", "before", "absent", "after"),
        ("prepared", "before", "absent", "after"),
        ("committing", "before", "absent", "after"),
        ("committing", "absent", "before", "after"),
        ("liveMoved", "absent", "before", "after"),
        ("liveMoved", "after", "before", "absent"),
        ("published", "after", "before", "absent"),
        ("committed", "after", "absent", "absent"),
        ("committed", "after", "before", "absent"),
        ("failed", "before", "absent", "after"),
        ("failed", "before", "absent", "absent"),
        ("recovered", "before", "absent", "absent"),
        ("committing", "corrupt", "absent", "after"),
    ];
    let markers = [
        variant("absent"),
        variant("complete"),
        json!({"kind":"sidecarOnly","fields":{"digestMatchesOwner":true}}),
        json!({"kind":"sidecarOnly","fields":{"digestMatchesOwner":false}}),
        variant("recordOnly"),
        variant("nonRegular"),
    ];
    let mut cases = Vec::new();
    for (phase, live, rollback, staging) in disks {
        for stable in &markers {
            for active in &markers {
                cases.push(json!({"p":variant(phase),"d":{
                    "live":variant(live), "rollback":variant(rollback),
                    "staging":variant(staging), "stableMarker":stable, "activeMarker":active
                }}));
            }
        }
    }
    cases
}
pub fn boundaries(f: &str) -> Vec<Value> {
    if let Some(n) = size(f) {
        return (0..n).map(|i| arg(f, i as u64)).collect();
    }
    if f == "decideRecovery" {
        return recovery_boundaries();
    }
    if f == "decideDetachedRecovery" {
        let mut cases: Vec<_> = (0_u64..512).map(|n| arg(f, n)).collect();
        for n in 0..40 {
            let digest = format!("matching-{n}");
            cases.push(
                json!({"p":variant("published"),"stored":digest,"expected":digest,"actual":digest}),
            );
        }
        return cases;
    }
    if f == "validGenerationChain" {
        (0_u64..512).map(|n| arg(f, n)).collect()
    } else {
        vec![]
    }
}
pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    if size(f).is_none()
        && ![
            "decideRecovery",
            "decideDetachedRecovery",
            "validGenerationChain",
        ]
        .contains(&f)
    {
        return None;
    }
    let f = f.to_owned();
    Some(any::<u64>().prop_map(move |n| arg(&f, n)).boxed())
}
pub fn exhaustive_domain_size(f: &str) -> Option<usize> {
    size(f)
}
pub fn exhaustive_domain(f: &str) -> Option<Vec<Value>> {
    size(f).map(|n| (0..n).map(|i| arg(f, i as u64)).collect())
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Runtime.DirTxnAtomicity",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
