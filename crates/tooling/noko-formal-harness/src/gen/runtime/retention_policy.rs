//! Generator definitions for Runtime.RetentionPolicy.

/// Boundary arguments for the function.
pub fn boundaries(function: &str) -> Vec<serde_json::Value> {
    match function {
        "planLogRetention" => (0..256).map(case).collect(),
        "planTerminalRetention" => (0..256).map(family_case).collect(),
        "descendantsOlderThanCutoff" => (1..257).map(tree_case).collect(),
        "shouldUnlinkLog" => (0..256).map(unlink_case).collect(),
        "logGraceInterval" => vec![serde_json::json!({})],
        _ => Vec::new(),
    }
}
fn case(n: u64) -> serde_json::Value {
    let entries: Vec<_> = (0..3).map(|i| {
        let hidden = (n >> (i + 2)) & 7 == 1;
        let directory = (n + i * 7).is_multiple_of(11);
        let young = (n + i * 3).is_multiple_of(5);
        serde_json::json!({"name":format!("{}log{i}", if hidden { "." } else { "" }),"kind":{"kind":if directory {"directory"} else {"regular"},"fields":{}},"hidden":hidden,"device":"1","inode":(i+1).to_string(),"size":((n >> (i*2)) % 4 + 1).to_string(),"modifiedAt":if young { (101 + (n + i) % 50).to_string() } else { ((n + i*17) % 100).to_string() }})
    }).collect();
    serde_json::json!({"p":{"maxAge":(86400 + n % 150).to_string(),"maxBytes":(n % 12 + 1).to_string(),"familyLimit":"3"},"now":"86500","entries":entries})
}
/// Random argument strategy for the function.
pub fn strategy(function: &str) -> Option<proptest::strategy::BoxedStrategy<serde_json::Value>> {
    use proptest::prelude::*;
    match function {
        "planLogRetention" => Some((0u64..100000).prop_map(case).boxed()),
        "planTerminalRetention" => Some((0u64..100000).prop_map(family_case).boxed()),
        "descendantsOlderThanCutoff" => Some((1u64..100000).prop_map(tree_case).boxed()),
        "shouldUnlinkLog" => Some((0u64..100000).prop_map(unlink_case).boxed()),
        "logGraceInterval" => Some(proptest::strategy::Just(serde_json::json!({})).boxed()),
        _ => None,
    }
}
/// Number of distinct arguments in a complete finite domain.
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "logGraceInterval").then_some(1)
}

/// The complete domain when an exhaustive floor is declared.
pub fn exhaustive_domain(function: &str) -> Option<Vec<serde_json::Value>> {
    (function == "logGraceInterval").then(|| vec![serde_json::json!({})])
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Runtime.RetentionPolicy",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};

fn family_case(n: u64) -> serde_json::Value {
    let statuses = [
        "completed",
        "failed",
        "cancelled",
        "created",
        "running",
        "suspended",
    ];
    let fs: Vec<_> = (0..3).map(|i| {
        let id = format!("root{i}");
        let status = if n % 4 <= 1 { "completed" } else { statuses[((n / 4 + i) % 6) as usize] };
        let protected = n % 8 == 7;
        let mode = n % 8;
        let member_ids = if mode == 4 { vec![id.clone(), format!("{id}-child")] } else { vec![id.clone()] };
        let member_statuses: Vec<_> = member_ids.iter().map(|_| serde_json::json!({"kind":status,"fields":{}})).collect();
        serde_json::json!({"rootId":id,"memberIds":member_ids,"memberStatuses":member_statuses,"updatedAt":(if (n >> (i + 3)) & 1 == 0 { 95 + (n + i) % 6 } else { (n + i*11) % 80 }).to_string(),"bytes":((n >> (i*2))%8 + 1).to_string(),"hasActiveLease":protected && n & (1 << (i+3)) != 0,"hasActiveTask":protected && n & (1 << (i+6)) != 0,"hasPendingHandover":protected && n & (1 << (i+9)) != 0,"isPinned":protected && n & (1 << (i+12)) != 0,"inKeptWorkflow":mode == 1 && i == 0,"lineageValid":!(mode == 2 && i == 0),"rootInScope":!(mode == 3 && i == 0)})
    }).collect();
    serde_json::json!({"p":{"maxAge":if n.is_multiple_of(2) {"1"} else {"80"},"maxBytes":(n % 20 + 1).to_string(),"familyLimit":"3"},"now":"101","fs":fs})
}

fn tree_case(n: u64) -> serde_json::Value {
    fn node(seed: u64, depth: u8, cutoff: u64) -> serde_json::Value {
        let file = |offset: u64| serde_json::json!({"kind":"file","fields":{"mtime":(cutoff + offset - 1).to_string()}});
        match (seed % 7, depth) {
            (0, _) => serde_json::json!({"kind":"unreadable","fields":{}}),
            (1..=3, _) | (_, 0) => file(seed % 3),
            _ => {
                let children: Vec<_> = (0..(seed % 3 + 1))
                    .map(|i| {
                        node(
                            seed.wrapping_mul(13).wrapping_add(i * 7 + 11) >> 1,
                            depth - 1,
                            cutoff,
                        )
                    })
                    .collect();
                serde_json::json!({"kind":"dir","fields":{"children":children}})
            }
        }
    }
    let cutoff = n % 100_000 + 10;
    serde_json::json!({"cutoff":cutoff.to_string(),"tree":node(n, 3, cutoff)})
}

fn unlink_case(n: u64) -> serde_json::Value {
    let selected = serde_json::json!({"name":"log","kind":{"kind":"regular","fields":{}},"hidden":false,"device":n.to_string(),"inode":"2","size":"3","modifiedAt":"4"});
    let mut current = selected.clone();
    if n.is_multiple_of(17) {
        current = serde_json::Value::Null;
    } else {
        for (bit, field, value) in [
            (0, "device", "100001"),
            (1, "inode", "3"),
            (2, "size", "4"),
            (3, "modifiedAt", "5"),
        ] {
            if n & (1 << bit) != 0 {
                current[field] = serde_json::json!(value);
            }
        }
    }
    serde_json::json!({"selected":selected,"current":current})
}
