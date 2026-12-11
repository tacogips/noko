use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_plugin_meta_write as meta;
use noko_plugin_tiktok_core::retry as tiktok;
use serde_json::{Value, json};

const MODULE: &str = "Plugins.SocialWebApple.SocialTierPolicy";
macro_rules! direct {
    ($name:literal, $call:ident) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Direct { call: $call },
        }
    };
}
macro_rules! relational {
    ($name:literal, $call:ident, $relation:ident, $why:literal) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Relational {
                call: $call,
                relation: $relation,
                why: $why,
            },
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    relational!(
        "reachableInFuel",
        reachable_fuel,
        same_set,
        "Archtest tier-isolation probes traverse a depth-layered WorkspaceGraph; Lean retains path duplicates and order."
    ),
    relational!(
        "reachableDeps",
        reachable_deps,
        same_set,
        "Archtest tier-isolation probes traverse a depth-layered WorkspaceGraph; Lean retains path duplicates and order."
    ),
    relational!(
        "tierSpec",
        tier_spec,
        same_tier,
        "Archtest tier-isolation probes traverse a depth-layered WorkspaceGraph; tier forbids come from the release catalog."
    ),
    relational!(
        "validPluginGraph",
        valid_graph,
        plugin_graph_admission,
        "Archtest plugin-coupling and catalog tier-isolation checks are compared on the representable acyclic, complete graph domain; missing source identities are model-only and compared by the relation; other unsupported structural or identity rules return Domain."
    ),
    AdapterEntry {
        module: MODULE,
        function: "exampleGraph",
        kind: AdapterKind::Exempt(Exemption::ModelFixture),
    },
    relational!(
        "edgeAllowed",
        edge_allowed,
        plugin_edge_admission,
        "Archtest plugin-coupling checks are compared on representable plugin-family edges; missing source identity is model-only and compared by the relation; other identities or layers without a matching rule return Domain."
    ),
    relational!(
        "forbiddenFor",
        forbidden_for,
        same_set,
        "Compares release catalog tier forbids as a set."
    ),
    direct!("classifyRisk", classify_risk),
    direct!("authorizeSpend", authorize_spend),
    AdapterEntry {
        module: MODULE,
        function: "reconcile",
        kind: AdapterKind::Relational {
            call: reconcile,
            relation: exact_journal_state,
            why: "Projects the journal transition for a reconciliation event.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "applyTransition",
        kind: AdapterKind::Relational {
            call: apply_transition,
            relation: exact_journal_state,
            why: "Projects the product journal transition onto the Lean journal state.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "applyDirectF2",
        kind: AdapterKind::Relational {
            call: direct_apply,
            relation: direct_apply_projection,
            why: "True is denied (exit 6); false reaches argument validation (exit 2) before policy evaluation, while Lean models policy denial for both.",
        },
    },
    direct!("resendAllowsRetry", resend_retry),
    direct!("resendFollowsRedirect", resend_redirect),
    direct!("classifyTikTok", classify_tiktok),
    AdapterEntry {
        module: MODULE,
        function: "tiktokAllowsRetry",
        kind: AdapterKind::Relational {
            call: tiktok_retry,
            relation: first_attempt_retry_decision,
            why: "Lean omits the retry attempt count; Rust is evaluated at the first attempt before the attempt limit",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "checkConfirmGate",
        kind: AdapterKind::Relational {
            call: confirm_gate,
            relation: confirm_relation,
            why: "Product gates also require a valid status or a nonempty Meta account.",
        },
    },
];
fn keys(v: &Value, names: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(v, names)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn tag(v: &Value) -> Result<&str, AdapterError> {
    keys(v, &["kind", "fields"])?;
    keys(&v["fields"], &[])?;
    v["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("kind".into()))
}
fn variant(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
// Convert the model graph to the same synthetic package graph consumed by archtest.
fn graph(v: &Value) -> Result<noko_archtest::metadata::WorkspaceGraph, AdapterError> {
    use noko_archtest::metadata::{Package, WorkspaceGraph};
    let nodes = v
        .as_array()
        .ok_or_else(|| AdapterError::Decode("graph".into()))?;
    let mut packages = Vec::new();
    for node in nodes {
        keys(node, &["id", "layer", "pluginId", "directDeps"])?;
        let name = text(&node["id"])?.to_owned();
        let layer = tag(&node["layer"])?;
        let plugin = node["pluginId"].as_str();
        let path = match layer {
            "plugin" => format!("crates/plugins/{}/{}", plugin.unwrap_or("missing"), name),
            "bin" => format!("bins/{name}"),
            "foundation" => format!("crates/foundation/{name}"),
            "sdk" => format!("crates/sdk/{name}"),
            "aiAgents" => format!("crates/ai-agents/{name}"),
            "core" => format!("crates/core/{name}"),
            "services" => format!("crates/services/{name}"),
            "app" => format!("crates/app/{name}"),
            "desktop" => format!("crates/desktop/{name}"),
            _ => return Err(AdapterError::Decode("layer".into())),
        };
        let dependencies = strings(&node["directDeps"])?;
        packages.push(Package {
            name,
            path: path.into(),
            dependencies,
        });
    }
    Ok(WorkspaceGraph::new(packages))
}
fn text(v: &Value) -> Result<&str, AdapterError> {
    v.as_str()
        .ok_or_else(|| AdapterError::Decode("string".into()))
}
fn strings(v: &Value) -> Result<Vec<String>, AdapterError> {
    v.as_array()
        .ok_or_else(|| AdapterError::Decode("strings".into()))?
        .iter()
        .map(|x| text(x).map(str::to_owned))
        .collect()
}
// Archtest's public tier checker owns the traversal. Layered synthetic packages
// make its unbounded closure represent a bounded number of model steps.
fn walk(
    g: &noko_archtest::metadata::WorkspaceGraph,
    starts: Vec<String>,
    fuel: usize,
) -> Vec<String> {
    use noko_archtest::metadata::{Package, WorkspaceGraph};
    use std::collections::{BTreeMap, BTreeSet};
    let mut names: BTreeSet<String> = starts.iter().cloned().collect();
    for package in &g.packages {
        names.insert(package.name.clone());
        names.extend(package.dependencies.iter().cloned());
    }
    let names: Vec<String> = names.into_iter().collect();
    let depth = fuel.min(names.len());
    let synthetic = |index: usize, level: usize| format!("formal-node-{index}-{level}");
    let mut packages = Vec::new();
    for (index, name) in names.iter().enumerate() {
        for level in 0..=depth {
            let dependencies = if level < depth {
                g.packages
                    .iter()
                    .find(|p| p.name == *name)
                    .map_or_else(Vec::new, |p| {
                        p.dependencies
                            .iter()
                            .filter_map(|dep| names.binary_search(dep).ok())
                            .map(|i| synthetic(i, level + 1))
                            .collect()
                    })
            } else {
                Vec::new()
            };
            packages.push(Package {
                name: synthetic(index, level),
                path: "crates/foundation/probe-node".into(),
                dependencies,
            });
        }
    }
    const PROBE: &str = "formal-probe";
    packages.push(Package {
        name: PROBE.into(),
        path: "bins/formal-probe".into(),
        dependencies: starts
            .iter()
            .filter_map(|s| names.binary_search(s).ok())
            .map(|i| synthetic(i, 0))
            .collect(),
    });
    let probe = WorkspaceGraph::new(packages);
    names
        .iter()
        .enumerate()
        .filter_map(|(index, name)| {
            let forbidden = (0..=depth).map(|level| synthetic(index, level)).collect();
            let rules = BTreeMap::from([(PROBE.to_owned(), forbidden)]);
            noko_archtest::rules::check_graph_with_forbids(&probe, &rules)
                .iter()
                .any(|v| v.rule == noko_archtest::RuleId::TierIsolation)
                .then(|| name.clone())
        })
        .collect()
}
fn deps(g: &noko_archtest::metadata::WorkspaceGraph, start: &str) -> Vec<String> {
    g.packages
        .iter()
        .find(|p| p.name == start)
        .map_or_else(Vec::new, |p| {
            walk(g, p.dependencies.clone(), g.packages.len())
        })
}
fn catalog() -> Result<std::collections::BTreeMap<String, Vec<String>>, AdapterError> {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    noko_archtest::rules::load_tier_forbids(&root).map_err(|e| AdapterError::Rust(e.to_string()))
}
fn reachable_fuel(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["g", "a", "a_1"])?;
    let g = graph(&v["g"])?;
    let n = crate::canon::decode_u64(&v["a"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(walk(
        &g,
        strings(&v["a_1"])?,
        usize::try_from(n)
            .unwrap_or(usize::MAX)
            .min(g.packages.len() + 1)
    )))
}
fn reachable_deps(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["g", "start"])?;
    Ok(json!(deps(&graph(&v["g"])?, text(&v["start"])?)))
}
fn forbidden_for(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["name"])?;
    Ok(json!(
        catalog()?
            .get(text(&v["name"])?)
            .cloned()
            .unwrap_or_default()
    ))
}
fn tier_spec(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["g", "name"])?;
    let name = text(&v["name"])?;
    Ok(
        json!({"name": name, "transitiveDeps": deps(&graph(&v["g"])?, name), "forbiddenCrates": catalog()?.get(name).cloned().unwrap_or_default()}),
    )
}
fn same_set(_: &Value, rust: &Value, lean: &Value) -> bool {
    fn set(v: &Value) -> Option<std::collections::BTreeSet<&str>> {
        v.as_array()?.iter().map(Value::as_str).collect()
    }
    matches!((set(rust), set(lean)), (Some(a), Some(b)) if a == b)
}
fn same_tier(_: &Value, rust: &Value, lean: &Value) -> bool {
    rust["name"] == lean["name"]
        && same_set(
            &Value::Null,
            &rust["transitiveDeps"],
            &lean["transitiveDeps"],
        )
        && same_set(
            &Value::Null,
            &rust["forbiddenCrates"],
            &lean["forbiddenCrates"],
        )
}
// These model attributes have no corresponding archtest path representation.
fn representable_edge(src: &Value, dst: &Value) -> Result<(), AdapterError> {
    let source_layer = tag(&src["layer"])?;
    let target_layer = tag(&dst["layer"])?;
    let source_id = src["pluginId"]
        .as_str()
        .filter(|id| !id.is_empty() && !id.contains('/'));
    if !matches!(source_layer, "plugin" | "bin")
        || (!src["pluginId"].is_null() && source_id.is_none())
    {
        return Err(AdapterError::Domain(
            "source plugin identity cannot be represented".into(),
        ));
    }
    match target_layer {
        "foundation" | "sdk" if dst["pluginId"].is_null() => {}
        "plugin"
            if dst["pluginId"]
                .as_str()
                .is_some_and(|id| !id.is_empty() && !id.contains('/')) =>
        {
            if source_layer == "bin" && source_id != dst["pluginId"].as_str() {
                return Err(AdapterError::Domain(
                    "bin family coupling is not checked by archtest".into(),
                ));
            }
        }
        "core" | "services" | "app" | "desktop" if source_layer == "plugin" => {}
        _ => {
            return Err(AdapterError::Domain(
                "target identity or layer cannot be represented".into(),
            ));
        }
    }
    if source_layer == "bin" && !matches!(target_layer, "foundation" | "sdk" | "plugin") {
        return Err(AdapterError::Domain(
            "bin layer coupling is not checked by archtest".into(),
        ));
    }
    Ok(())
}
fn edge_allowed(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["src", "dst"])?;
    let src = &v["src"];
    let dst = &v["dst"];
    // The standalone edge projection uses a plugin source; bins do not have
    // a corresponding archtest family-coupling check.
    if tag(&src["layer"])? != "plugin" {
        return Err(AdapterError::Domain("edge source must be a plugin".into()));
    }
    representable_edge(src, dst)?;
    if text(&src["id"])? == text(&dst["id"])? {
        return Err(AdapterError::Domain("duplicate package names".into()));
    }
    let mut nodes = vec![src.clone(), dst.clone()];
    nodes[0]["directDeps"] = json!([text(&dst["id"])?]);
    let g = graph(&json!(nodes))?;
    Ok(json!(
        !noko_archtest::rules::check_graph_with_forbids(&g, &catalog()?)
            .iter()
            .any(|v| v.rule == noko_archtest::RuleId::PluginCoupling)
    ))
}
fn valid_graph(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["g"])?;
    let g = graph(&v["g"])?;
    let nodes = v["g"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("graph".into()))?;
    let forbids = catalog()?;
    let mut names = std::collections::BTreeSet::new();
    for node in nodes {
        if !names.insert(text(&node["id"])?) {
            return Err(AdapterError::Domain("duplicate package names".into()));
        }
    }
    for node in nodes {
        let layer = tag(&node["layer"])?;
        if !matches!(layer, "plugin" | "bin") {
            continue;
        }
        let name = text(&node["id"])?;
        let identity = node["pluginId"]
            .as_str()
            .filter(|id| !id.is_empty() && !id.contains('/'));
        if identity.is_none() && !node["pluginId"].is_null() {
            return Err(AdapterError::Domain(
                "missing source plugin identity".into(),
            ));
        }
        if layer == "plugin" && forbids.contains_key(name) {
            return Err(AdapterError::Domain(
                "catalog forbids are checked only for bins".into(),
            ));
        }
        for dep in strings(&node["directDeps"])? {
            let target = nodes
                .iter()
                .find(|n| n["id"].as_str() == Some(&dep))
                .ok_or_else(|| AdapterError::Domain("missing dependency".into()))?;
            representable_edge(node, target)?;
        }
        if deps(&g, name).iter().any(|dep| dep == name) {
            return Err(AdapterError::Domain(
                "archtest does not enforce cycle rejection".into(),
            ));
        }
        // Archtest also applies naming-based tier rules absent from the model.
        if layer == "bin"
            && matches!(
                name.rsplit('-').next(),
                Some("reader" | "read" | "writer" | "write" | "draft")
            )
        {
            for dep in deps(&g, name) {
                if let Some(target) = nodes.iter().find(|n| n["id"].as_str() == Some(&dep))
                    && tag(&target["layer"])? == "plugin"
                    && matches!(
                        dep.rsplit('-').next(),
                        Some(
                            "reader"
                                | "read"
                                | "writer"
                                | "write"
                                | "draft"
                                | "outbound"
                                | "sender"
                                | "send"
                                | "remove"
                                | "delete"
                                | "deleter"
                                | "admin"
                                | "broker"
                                | "mailbox"
                                | "ingest"
                        )
                    )
                    && !forbids.get(name).is_some_and(|items| items.contains(&dep))
                {
                    // A catalog forbid is already modeled; other tier checks are not.
                    return Err(AdapterError::Domain(
                        "archtest naming-based tier classification".into(),
                    ));
                }
            }
        }
    }
    Ok(json!(
        !noko_archtest::rules::check_graph_with_forbids(&g, &forbids)
            .iter()
            .any(|v| matches!(
                v.rule,
                noko_archtest::RuleId::PluginCoupling | noko_archtest::RuleId::TierIsolation
            ) && g.packages.iter().any(|p| p.path == v.path
                && (p.path.starts_with("crates/plugins") || p.path.starts_with("bins"))))
    ))
}
fn classify_risk(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["terms"])?;
    let terms = v["terms"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("terms".into()))?
        .iter()
        .map(|x| match tag(x)? {
            "benign" => Ok(meta::TermKind::Benign),
            "highImpactTerm" => Ok(meta::TermKind::HighImpact),
            "spendTerm" => Ok(meta::TermKind::Spend),
            "deniedTerm" => Ok(meta::TermKind::Denied),
            _ => Err(AdapterError::Decode("term".into())),
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(variant(match meta::classify_risk(&terms) {
        meta::RiskLevel::Low => "low",
        meta::RiskLevel::HighImpact => "highImpact",
        meta::RiskLevel::Spend => "spend",
        meta::RiskLevel::Denied => "denied",
    }))
}
fn authorize_spend(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["mode", "liabilityCents"])?;
    let mode = match tag(&v["mode"])? {
        "verifiedNonBillableTest" => meta::AccountMode::VerifiedNonBillableTest,
        "billable" => meta::AccountMode::Billable,
        "unverified" => meta::AccountMode::Unverified,
        _ => return Err(AdapterError::Decode("mode".into())),
    };
    let n = crate::canon::decode_u64(&v["liabilityCents"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(variant(if meta::authorize_spend(mode, n) {
        "authorized"
    } else {
        "denied"
    }))
}
fn journal_state(v: &Value) -> Result<noko_plugin_meta_journal::MutationState, AdapterError> {
    use noko_plugin_meta_journal::MutationState as S;
    Ok(match tag(v)? {
        "prepared" => S::Prepared,
        "inFlight" => S::InFlight,
        "succeeded" => S::Succeeded,
        "outcomeUnknown" => S::OutcomeUnknown,
        "failedSafeToRetry" => S::FailedSafeToRetry,
        _ => return Err(AdapterError::Decode("state".into())),
    })
}
fn journal_verdict(v: &Value) -> Result<noko_plugin_meta_journal::ReconcileVerdict, AdapterError> {
    use noko_plugin_meta_journal::ReconcileVerdict as V;
    Ok(match tag(v)? {
        "verifiedEffect" => V::VerifiedEffect,
        "verifiedNoEffect" => V::VerifiedNoEffect,
        "pending" => V::Pending,
        "unavailable" => V::Unavailable,
        _ => return Err(AdapterError::Decode("verdict".into())),
    })
}
fn journal_result(
    state: noko_plugin_meta_journal::MutationState,
    event: noko_plugin_meta_journal::JournalEvent,
) -> Value {
    use noko_plugin_meta_journal::MutationState as S;
    variant(match noko_plugin_meta_journal::transition(state, event) {
        S::Prepared => "prepared",
        S::InFlight => "inFlight",
        S::Succeeded => "succeeded",
        S::OutcomeUnknown => "outcomeUnknown",
        S::FailedSafeToRetry => "failedSafeToRetry",
    })
}
fn reconcile(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["state", "v"])?;
    Ok(journal_result(
        journal_state(&v["state"])?,
        noko_plugin_meta_journal::JournalEvent::Reconcile(journal_verdict(&v["v"])?),
    ))
}
fn apply_transition(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_meta_journal::JournalEvent as E;
    keys(v, &["state", "ev"])?;
    let ev = &v["ev"];
    keys(ev, &["kind", "fields"])?;
    let kind = ev["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("event".into()))?;
    let event = match kind {
        "reconcile" => {
            keys(&ev["fields"], &["v"])?;
            E::Reconcile(journal_verdict(&ev["fields"]["v"])?)
        }
        _ => {
            keys(&ev["fields"], &[])?;
            match kind {
                "beginSend" => E::BeginSend,
                "http2xx" => E::HttpSuccess,
                "http4xxSafe" => E::HttpSafeFailure,
                "ambiguousOr3xx" => E::Ambiguous,
                _ => return Err(AdapterError::Decode("event".into())),
            }
        }
    };
    Ok(journal_result(journal_state(&v["state"])?, event))
}
fn direct_apply(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["_apply"])?;
    let flag = v["_apply"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("_apply".into()))?;
    let args = vec![
        "graph".to_owned(),
        "post".to_owned(),
        "--apply".to_owned(),
        flag.to_string(),
    ];
    let result = noko_plugin_meta_cli_writer::run(&args);
    Ok(json!(result.exit_code))
}
fn confirm_gate(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["a"])?;
    let a = &v["a"];
    keys(a, &["kind", "fields"])?;
    let fields = &a["fields"];
    let text = |key: &str| {
        fields[key]
            .as_str()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let accepted = match a["kind"].as_str() {
        Some("instagram") => {
            keys(fields, &["yesFlag"])?;
            noko_plugin_instagram_write::require_confirmation(
                fields["yesFlag"]
                    .as_bool()
                    .ok_or_else(|| AdapterError::Decode("yesFlag".into()))?,
            )
            .is_ok()
        }
        Some("meta") => {
            keys(fields, &["adAccount", "confirmAccount"])?;
            let plan =
                meta::MutationPlan::new(text("adAccount")?.into(), "create".into(), "{}".into(), 1);
            plan.is_valid(text("confirmAccount")?, 1)
        }
        Some("tiktok") => {
            keys(fields, &["status", "confirmStatus"])?;
            let ops = vec!["ads.status.update".to_owned()];
            let ids = vec!["123".to_owned()];
            let policy = noko_plugin_tiktok_write::WritePolicy {
                capability: true,
                operations: &ops,
                advertisers: &ids,
            };
            let req = noko_plugin_tiktok_write::StatusUpdate {
                operation: "ads.status.update",
                advertiser: "123",
                resource_id: "456",
                resource_family: "MANUAL",
                status: text("status")?,
                confirm_status: Some(text("confirmStatus")?),
            };
            noko_plugin_tiktok_write::prepare_update(&policy, &req).is_ok()
        }
        _ => return Err(AdapterError::Decode("confirmation kind".into())),
    };
    Ok(json!(accepted))
}
fn confirm_relation(input: &Value, rust: &Value, lean: &Value) -> bool {
    let fields = &input["a"]["fields"];
    let extra = match input["a"]["kind"].as_str() {
        Some("meta") => fields["adAccount"].as_str().is_some_and(|s| !s.is_empty()),
        Some("tiktok") => matches!(fields["status"].as_str(), Some("ENABLE" | "DISABLE")),
        _ => true,
    };
    rust.as_bool() == lean.as_bool().map(|value| value && extra)
}

fn method(v: &Value) -> Result<&'static str, AdapterError> {
    match tag(v)? {
        "get" => Ok("GET"),
        "post" => Ok("POST"),
        "patch" => Ok("PATCH"),
        "put" => Ok("PUT"),
        "delete" => Ok("DELETE"),
        _ => Err(AdapterError::Decode("method".into())),
    }
}
fn resend_retry(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["m", "key"])?;
    let method = method(&v["m"])?
        .parse()
        .map_err(|_| AdapterError::Decode("method".into()))?;
    let key = v["key"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("key".into()))?;
    Ok(json!(noko_plugin_resend_core::retry::allows_retry(
        &method, key
    )))
}
fn resend_redirect(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["a"])?;
    let method = method(&v["a"])?
        .parse()
        .map_err(|_| AdapterError::Decode("method".into()))?;
    Ok(json!(matches!(
        noko_plugin_resend_core::transport::redirect_policy(&method),
        noko_httpx::RedirectPolicy::Follow(_)
    )))
}
fn stage(v: &Value) -> Result<tiktok::Stage, AdapterError> {
    Ok(match tag(v)? {
        "noneStage" => tiktok::Stage::None,
        "dns" => tiktok::Stage::Dns,
        "connect" => tiktok::Stage::Connect,
        "tls" => tiktok::Stage::Tls,
        "requestWriting" => tiktok::Stage::RequestWriting,
        "responseReading" => tiktok::Stage::ResponseReading,
        _ => return Err(AdapterError::Decode("stage".into())),
    })
}
fn cause(v: &Value) -> Result<tiktok::Cause, AdapterError> {
    Ok(match tag(v)? {
        "badUrl" => tiktok::Cause::BadUrl,
        "timeout" => tiktok::Cause::Timeout,
        "offline" => tiktok::Cause::Offline,
        "connectionRefused" => tiktok::Cause::ConnectionRefused,
        "reset" => tiktok::Cause::Reset,
        "other" => tiktok::Cause::Other,
        _ => return Err(AdapterError::Decode("cause".into())),
    })
}
fn classify_tiktok(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["stage", "cause"])?;
    Ok(variant(
        match tiktok::classify(stage(&v["stage"])?, cause(&v["cause"])?) {
            tiktok::Class::PreDispatchPermanent => "preDispatchPermanent",
            tiktok::Class::PreDispatchTransient => "preDispatchTransient",
            tiktok::Class::UnknownTransient => "unknownTransient",
            tiktok::Class::UnknownPermanent => "unknownPermanent",
        },
    ))
}
fn tiktok_retry(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["mode", "stage", "cause"])?;
    let mode = match tag(&v["mode"])? {
        "safeRead" => tiktok::Mode::SafeRead,
        "write" => tiktok::Mode::Write,
        _ => return Err(AdapterError::Decode("mode".into())),
    };
    Ok(json!(tiktok::allows_retry(
        mode,
        tiktok::classify(stage(&v["stage"])?, cause(&v["cause"])?),
        1
    )))
}
fn plugin_graph_admission(input: &Value, a: &Value, b: &Value) -> bool {
    let missing = input["g"].as_array().is_some_and(|nodes| {
        nodes.iter().any(|node| {
            matches!(tag(&node["layer"]), Ok("plugin" | "bin")) && node["pluginId"].is_null()
        })
    });
    a == b || (missing && *a == json!(true) && *b == json!(false))
}
fn plugin_edge_admission(input: &Value, a: &Value, b: &Value) -> bool {
    a == b || (input["src"]["pluginId"].is_null() && *a == json!(true) && *b == json!(false))
}
fn exact_journal_state(_: &Value, a: &Value, b: &Value) -> bool {
    a == b
}
fn direct_apply_projection(input: &Value, rust: &Value, lean: &Value) -> bool {
    let expected = if input["_apply"] == true { 6 } else { 2 };
    rust.as_i64() == Some(expected) && *lean == variant("policyDenied")
}
fn first_attempt_retry_decision(_: &Value, a: &Value, b: &Value) -> bool {
    a == b
}

#[cfg(test)]
mod tests {
    #[test]
    fn replay_social_tier_policy() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/formal/Plugins.SocialWebApple.SocialTierPolicy.jsonl");
        crate::vectors::replay_vectors(&path).expect("SocialTierPolicy vectors must replay");
    }
}
