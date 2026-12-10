//! Inputs for social policy comparisons.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
const TERMS: [&str; 4] = ["benign", "highImpactTerm", "spendTerm", "deniedTerm"];
const MODES: [&str; 3] = ["verifiedNonBillableTest", "billable", "unverified"];
const METHODS: [&str; 5] = ["get", "post", "patch", "put", "delete"];
const STAGES: [&str; 6] = [
    "noneStage",
    "dns",
    "connect",
    "tls",
    "requestWriting",
    "responseReading",
];
const CAUSES: [&str; 6] = [
    "timeout",
    "offline",
    "connectionRefused",
    "reset",
    "badUrl",
    "other",
];
fn variant(kind: &str) -> Value {
    json!({"kind": kind, "fields": {}})
}
fn finite(function: &str) -> Option<Vec<Value>> {
    let mut values = Vec::new();
    match function {
        "reconcile" | "applyTransition" => {
            let states = [
                "prepared",
                "inFlight",
                "succeeded",
                "outcomeUnknown",
                "failedSafeToRetry",
            ];
            let verdicts = [
                "verifiedEffect",
                "verifiedNoEffect",
                "pending",
                "unavailable",
            ];
            for state in states {
                if function == "reconcile" {
                    for verdict in verdicts {
                        values.push(json!({"state":variant(state),"v":variant(verdict)}));
                    }
                } else {
                    for event in ["beginSend", "http2xx", "http4xxSafe", "ambiguousOr3xx"] {
                        values.push(json!({"state":variant(state),"ev":variant(event)}));
                    }
                    for verdict in verdicts {
                        values.push(json!({"state":variant(state),"ev":{"kind":"reconcile","fields":{"v":variant(verdict)}}}));
                    }
                }
            }
        }
        "applyDirectF2" => {
            values.push(json!({"_apply":true}));
            values.push(json!({"_apply":false}));
        }
        "checkConfirmGate" => {
            for yes in [true, false] {
                values.push(json!({"a":{"kind":"instagram","fields":{"yesFlag":yes}}}));
            }
            for (status, confirmation) in [
                ("ENABLE", "ENABLE"),
                ("ENABLE", "DISABLE"),
                ("bad", "bad"),
                ("", ""),
            ] {
                values.push(json!({"a":{"kind":"tiktok","fields":{"status":status,"confirmStatus":confirmation}}}));
            }
            for (account, confirmation) in [("act_1", "act_1"), ("act_1", "act_2"), ("", "")] {
                values.push(json!({"a":{"kind":"meta","fields":{"adAccount":account,"confirmAccount":confirmation}}}));
            }
        }
        "resendAllowsRetry" => {
            for m in METHODS {
                for key in [false, true] {
                    values.push(json!({"m":variant(m),"key":key}));
                }
            }
        }
        "resendFollowsRedirect" => {
            for m in METHODS {
                values.push(json!({"a":variant(m)}));
            }
        }
        "classifyTikTok" => {
            for stage in STAGES {
                for cause in CAUSES {
                    values.push(json!({"stage":variant(stage),"cause":variant(cause)}));
                }
            }
        }
        "tiktokAllowsRetry" => {
            for mode in ["safeRead", "write"] {
                for stage in STAGES {
                    for cause in CAUSES {
                        values.push(json!({"mode":variant(mode),"stage":variant(stage),"cause":variant(cause)}));
                    }
                }
            }
        }
        _ => return None,
    }
    Some(values)
}
fn node(id: &str, layer: &str, plugin: Option<&str>, deps: Vec<String>) -> Value {
    json!({"id": id, "layer": variant(layer), "pluginId": plugin, "directDeps": deps})
}

fn graph_input(function: &str, g: Value, start: &str, fuel: usize) -> Value {
    match function {
        "reachableInFuel" => json!({"g": g, "a": fuel.to_string(), "a_1": [start]}),
        "reachableDeps" => json!({"g": g, "start": start}),
        "tierSpec" => json!({"g": g, "name": start}),
        _ => json!({"g": g}),
    }
}

fn graph_boundaries(function: &str) -> Vec<Value> {
    let chain = json!([
        node("a", "plugin", Some("x"), vec!["b".into()]),
        node("b", "sdk", Some("odd"), vec!["c".into()]),
        node("c", "foundation", None, vec!["missing".into()]),
    ]);
    let cycle = json!([
        node("a", "plugin", None, vec!["b".into(), "a".into()]),
        node("b", "core", None, vec!["a".into()]),
    ]);
    let tier = json!([
        node("noko-x-reader", "bin", Some("x"), vec!["middle".into()]),
        node(
            "middle",
            "services",
            None,
            vec!["noko-plugin-x-write".into()]
        ),
        node("noko-plugin-x-write", "plugin", Some("x"), vec![]),
    ]);
    let mut values = Vec::new();
    for (g, start) in [(chain, "a"), (cycle, "a"), (tier, "noko-x-reader")] {
        let n = g.as_array().map_or(0, Vec::len);
        for fuel in [0, n.saturating_sub(1), n + 1] {
            values.push(graph_input(function, g.clone(), start, fuel));
        }
    }
    values
}

pub fn boundaries(function: &str) -> Vec<Value> {
    if let Some(values) = finite(function) {
        return values;
    }
    match function {
        "reachableInFuel" | "reachableDeps" | "tierSpec" => graph_boundaries(function),
        "validPluginGraph" => vec![
            json!({"g": [
                node("noko-x-reader", "bin", Some("x"), vec!["noko-plugin-x-write".into()]),
                node("noko-plugin-x-write", "plugin", Some("x"), vec![]),
            ]}),
            json!({"g": []}),
        ],
        "edgeAllowed" => ["plugin", "foundation", "sdk", "core", "services", "app", "desktop"]
            .into_iter()
            .map(|layer| json!({"src": node("source", "plugin", Some("x"), vec![]),
                "dst": node("target", layer, if layer == "plugin" { Some("y") } else { None }, vec![])}))
            .collect(),
        "forbiddenFor" => [
            "noko-x-reader",
            "noko-x-writer",
            "noko-instagram-reader",
            "noko-instagram-writer",
            "noko-meta-marketing-reader",
            "noko-meta-marketing-writer",
            "noko-meta-marketing-deleter",
            "noko-meta-marketing-trusted-head-broker",
            "noko-tiktok-business-reader",
            "noko-tiktok-business-writer",
            "noko-resend-reader",
            "noko-resend-writer",
            "noko-thread-reader",
            "noko-thread-writer",
        ]
        .into_iter()
        .map(|name| json!({"name":name}))
        .collect(),
        "classifyRisk" => vec![
            json!({"terms":[]}),
            json!({"terms":TERMS.iter().map(|s| variant(s)).collect::<Vec<_>>()}),
        ],
        "authorizeSpend" => MODES
            .into_iter()
            .flat_map(|m| {
                [0u64, 1, u64::MAX]
                    .into_iter()
                    .map(move |n| json!({"mode":variant(m),"liabilityCents":n.to_string()}))
            })
            .collect(),
        _ => Vec::new(),
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if matches!(function, "reachableInFuel" | "reachableDeps" | "tierSpec") {
        let function = function.to_owned();
        return Some(
            (3usize..7, any::<u64>(), any::<u64>(), 0usize..8)
                .prop_map(move |(n, layers, edges, fuel)| {
                    let names: Vec<_> = (0..n).map(|i| format!("node-{i}")).collect();
                    let kinds = [
                        "foundation",
                        "sdk",
                        "aiAgents",
                        "plugin",
                        "core",
                        "services",
                        "app",
                        "desktop",
                        "bin",
                    ];
                    let nodes: Vec<_> = (0..n)
                        .map(|i| {
                            let layer = kinds[((layers >> (i * 5)) as usize) % kinds.len()];
                            let plugin = match (layers >> (i * 5 + 4)) & 1 {
                                0 => None,
                                _ => Some(if i % 2 == 0 { "x" } else { "y" }),
                            };
                            let deps = (0..n)
                                .filter(|j| (edges >> (i * n + j)) & 1 != 0)
                                .map(|j| names[j].clone())
                                .collect();
                            node(&names[i], layer, plugin, deps)
                        })
                        .collect();
                    graph_input(&function, json!(nodes), &names[0], fuel % (n + 2))
                })
                .boxed(),
        );
    }
    if function == "edgeAllowed" {
        return Some((0usize..7, 0usize..5, 0usize..5, any::<u32>()).prop_map(|(layer, source_family, target_family, serial)| {
            let kinds = ["plugin", "foundation", "sdk", "core", "services", "app", "desktop"];
            let families = ["x", "instagram", "meta", "tiktok", "resend"];
            let dst_layer = kinds[layer];
            let dst_plugin = if dst_layer == "plugin" { Some(families[target_family]) } else { None };
            json!({"src": node(&format!("source-{serial}"), "plugin", Some(families[source_family]), vec![]), "dst": node(&format!("target-{serial}"), dst_layer, dst_plugin, vec![])})
        }).boxed());
    }
    if function == "validPluginGraph" {
        return Some(
            (3usize..7, any::<u64>(), any::<u64>())
                .prop_map(|(n, layers, edges)| {
                    let names: Vec<_> = (0..n).map(|i| format!("node-{i}")).collect();
                    let kinds = ["plugin", "foundation", "sdk", "core", "services", "app"];
                    let nodes: Vec<_> = (0..n)
                        .map(|i| {
                            let layer = kinds[((layers >> (i * 4)) as usize) % kinds.len()];
                            let plugin = if layer == "plugin" {
                                Some(if i % 2 == 0 { "x" } else { "y" })
                            } else {
                                None
                            };
                            let deps = ((i + 1)..n)
                                .filter(|j| (edges >> (i * n + j)) & 1 != 0)
                                .map(|j| names[j].clone())
                                .collect();
                            node(&names[i], layer, plugin, deps)
                        })
                        .collect();
                    json!({"g": nodes})
                })
                .boxed(),
        );
    }
    if function == "forbiddenFor" {
        return Some(
            any::<u32>()
                .prop_map(|n| json!({"name": format!("unknown-{n}")}))
                .boxed(),
        );
    }
    if function == "checkConfirmGate" {
        return Some((any::<u32>(), any::<bool>()).prop_map(|(n,same)| { let account = format!("act_{n}"); json!({"a":{"kind":"meta","fields":{"adAccount":account,"confirmAccount":if same { account.clone() } else { "other".to_owned() }}}}) }).boxed());
    }
    if let Some(values) = finite(function) {
        return Some(proptest::sample::select(values).boxed());
    }
    match function {
        "classifyRisk" => Some(proptest::collection::vec(0usize..4, 0..16).prop_map(|terms| json!({"terms":terms.into_iter().map(|i| variant(TERMS[i])).collect::<Vec<_>>()})).boxed()),
        "authorizeSpend" => Some((0usize..3, any::<u64>()).prop_map(|(i,n)| json!({"mode":variant(MODES[i]),"liabilityCents":n.to_string()})).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    exhaustive_domain(function).map(|v| v.len())
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    if function == "checkConfirmGate" {
        None
    } else {
        finite(function)
    }
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.SocialWebApple.SocialTierPolicy",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
