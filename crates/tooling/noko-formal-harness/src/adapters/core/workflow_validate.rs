use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_workflow::model::policy::{StallRecoveryPolicy, resolve_stall_recovery};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

fn policy(value: &Value) -> Result<StallRecoveryPolicy, AdapterError> {
    let number = |key: &str| -> Result<Option<u64>, AdapterError> {
        match value.get(key) {
            Some(Value::Null) => Ok(None),
            Some(Value::String(s)) => s
                .parse()
                .map(Some)
                .map_err(|e: std::num::ParseIntError| AdapterError::Decode(e.to_string())),
            _ => Err(AdapterError::Decode(format!("missing or invalid {key}"))),
        }
    };
    let cap = |key| -> Result<Option<u32>, AdapterError> {
        number(key)?
            .map(|n| u32::try_from(n).map_err(|e| AdapterError::Domain(e.to_string())))
            .transpose()
    };
    Ok(StallRecoveryPolicy {
        enabled: match value.get("enabled") {
            Some(Value::Bool(b)) => Some(*b),
            Some(Value::Null) => None,
            _ => return Err(AdapterError::Decode("invalid enabled".into())),
        },
        check_interval_seconds: number("checkIntervalSeconds")?,
        stall_threshold_seconds: number("stallThresholdSeconds")?,
        nudge_grace_seconds: number("nudgeGraceSeconds")?,
        max_nudges: cap("maxNudges")?,
        max_handover_restarts: cap("maxHandoverRestarts")?,
        ..Default::default()
    })
}
fn projection(p: noko_workflow::model::policy::ResolvedStallPolicy) -> Value {
    json!({"enabled": p.enabled, "checkIntervalSeconds": p.check_interval_seconds.to_string(),
        "stallThresholdSeconds": p.stall_threshold_seconds.to_string(), "nudgeGraceSeconds": p.nudge_grace_seconds.to_string(),
        "maxNudges": p.max_nudges.to_string(), "maxHandoverRestarts": p.max_handover_restarts.to_string()})
}
fn field<'a>(v: &'a Value, key: &str) -> Result<&'a Value, AdapterError> {
    v.get(key)
        .ok_or_else(|| AdapterError::Decode(format!("missing {key}")))
}
fn resolve(v: &Value) -> Result<Value, AdapterError> {
    let defaults = policy(field(v, "defaults")?)?;
    let node = policy(field(v, "node")?)?;
    let step = policy(field(v, "step")?)?;
    let request = policy(field(v, "runReq")?)?;
    Ok(projection(resolve_stall_recovery(
        Some(&defaults),
        Some(&node),
        Some(&step),
        Some(&request),
    )))
}
fn overlay(v: &Value) -> Result<Value, AdapterError> {
    let base = policy(field(v, "base")?)?;
    let overrides = policy(field(v, "p")?)?;
    Ok(projection(resolve_stall_recovery(
        Some(&base),
        None,
        None,
        Some(&overrides),
    )))
}
fn defaults(_: &Value) -> Result<Value, AdapterError> {
    Ok(projection(resolve_stall_recovery(None, None, None, None)))
}
fn equal(_: &Value, rust: &Value, lean: &Value) -> bool {
    rust == lean
}

fn validate_graph(
    ids: &[String],
    entry: &str,
    transitions: &[(String, String)],
    stalls: Option<&[Value]>,
    plugins: &BTreeMap<String, bool>,
) -> Result<Value, AdapterError> {
    use noko_workflow::{
        model::{AuthoredWorkflow, WorkflowDefinition},
        validate::{DefaultValidator, PluginCatalog, ValidationContext},
    };
    let mut unique = BTreeSet::new();
    let nodes: Vec<_> = ids
        .iter()
        .filter(|id| unique.insert((*id).clone()))
        .map(|id| match plugins.get(id) {
            Some(true) => {
                json!({"id":id,"kind":"plugin","pluginId":"noko/test","sandbox":{},"container":{}})
            }
            Some(false) => json!({"id":id,"kind":"plugin","pluginId":"noko/test"}),
            None => json!({"id":id,"kind":"agent"}),
        })
        .collect();
    let steps: Vec<_> = ids
        .iter()
        .enumerate()
        .map(|(index, id)| {
            let mut item = json!({"id":id,"nodeId":id});
            if let Some(stalls) = stalls {
                item["stallRecovery"] = stalls[index].clone();
            }
            item
        })
        .collect();
    let transitions: Vec<_> = transitions
        .iter()
        .map(|(from, to)| json!({"fromStepId":from,"target":{"kind":"local","toStepId":to}}))
        .collect();
    let source: AuthoredWorkflow = serde_json::from_value(json!({"id":"formal", "nodes":nodes, "steps":steps, "transitions":transitions, "entryStepId":entry})).map_err(|e| AdapterError::Domain(e.to_string()))?;
    let definition =
        WorkflowDefinition::materialize(source).map_err(|e| AdapterError::Domain(e.to_string()))?;
    let catalog = PluginCatalog {
        allowed: if plugins.is_empty() {
            BTreeSet::new()
        } else {
            BTreeSet::from([noko_workflow::model::PluginId::new("noko/test")
                .map_err(|e| AdapterError::Domain(e.to_string()))?])
        },
    };
    Ok(json!(
        DefaultValidator
            .validate(
                definition,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &[]
                }
            )
            .is_ok()
    ))
}
fn ids(v: &Value) -> Result<Vec<String>, AdapterError> {
    serde_json::from_value(v.clone()).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn targets(value: &Value, from: &str) -> Result<Vec<(String, String)>, AdapterError> {
    ["toStepId", "resumeStepId", "joinStepId"]
        .iter()
        .filter_map(|key| match value.get(*key) {
            Some(Value::Null) => None,
            Some(Value::String(s)) => Some(Ok((from.to_owned(), s.clone()))),
            _ => Some(Err(AdapterError::Decode(format!("invalid {key}")))),
        })
        .collect()
}
fn workflow(v: &Value) -> Result<Value, AdapterError> {
    let wf = field(v, "wf")?;
    let entry = field(wf, "entryStepId")?
        .as_str()
        .ok_or_else(|| AdapterError::Decode("invalid entry".into()))?;
    let steps = field(wf, "steps")?
        .as_array()
        .ok_or_else(|| AdapterError::Decode("invalid steps".into()))?;
    let mut ids = Vec::new();
    let mut transitions = Vec::new();
    let mut stalls = Vec::new();
    let mut plugins = BTreeMap::new();
    for step in steps {
        let id = field(step, "stepId")?
            .as_str()
            .ok_or_else(|| AdapterError::Decode("invalid stepId".into()))?;
        let conflict = field(step, "nodeKind")? == "plugin"
            && field(step, "hasSandbox")? == true
            && field(step, "hasContainer")? == true
            && field(step, "hasRemotePlacement")? == false
            && field(step, "pluginAuth")? == "builtinCatalog";
        let plain_plugin = field(step, "nodeKind")? == "plugin"
            && field(step, "hasSandbox")? == false
            && field(step, "hasContainer")? == false
            && field(step, "hasRemotePlacement")? == false
            && field(step, "pluginAuth")? == "builtinCatalog";
        if conflict || plain_plugin {
            if plugins.insert(id.to_owned(), conflict).is_some() {
                return Err(AdapterError::Domain(
                    "duplicate plugin step IDs are not represented".into(),
                ));
            }
        } else if field(step, "nodeKind")? != "agent"
            || field(step, "hasSandbox")? != false
            || field(step, "hasContainer")? != false
            || field(step, "hasRemotePlacement")? != false
        {
            return Err(AdapterError::Domain(
                "only plain agent steps are represented".into(),
            ));
        }
        let stall = policy(field(step, "resolvedStall")?)?;
        stalls.push(serde_json::to_value(stall).map_err(|e| AdapterError::Decode(e.to_string()))?);
        ids.push(id.to_owned());
        for t in field(step, "transitions")?
            .as_array()
            .ok_or_else(|| AdapterError::Decode("invalid transitions".into()))?
        {
            transitions.extend(targets(t, id)?);
        }
    }
    validate_graph(&ids, entry, &transitions, Some(&stalls), &plugins)
}
fn target(v: &Value) -> Result<Value, AdapterError> {
    let mut ids = ids(field(v, "ids")?)?;
    let t = json!({"toStepId":field(v,"target")?,"resumeStepId":null,"joinStepId":null});
    if ids.is_empty() {
        let mut sentinel = "formal-sentinel".to_owned();
        while t["toStepId"] == sentinel {
            sentinel.push('_');
        }
        ids.push(sentinel);
    }
    let from = &ids[0];
    validate_graph(&ids, from, &targets(&t, from)?, None, &BTreeMap::new())
}
fn transition(v: &Value) -> Result<Value, AdapterError> {
    let mut ids = ids(field(v, "ids")?)?;
    let t = field(v, "t")?;
    if ids.is_empty() {
        let mut sentinel = "formal-sentinel".to_owned();
        while ["toStepId", "resumeStepId", "joinStepId"]
            .iter()
            .any(|key| t[*key] == sentinel)
        {
            sentinel.push('_');
        }
        ids.push(sentinel);
    }
    let from = &ids[0];
    validate_graph(&ids, from, &targets(t, from)?, None, &BTreeMap::new())
}
fn step(v: &Value) -> Result<Value, AdapterError> {
    let ids = ids(field(v, "ids")?)?;
    let s = field(v, "s")?;
    let id = field(s, "stepId")?
        .as_str()
        .ok_or_else(|| AdapterError::Decode("invalid stepId".into()))?;
    if !ids.iter().any(|i| i == id) {
        return Err(AdapterError::Domain("step must be in ids".into()));
    }
    let wf = json!({"wf":{"entryStepId":id,"steps": ids.iter().map(|i| if i == id { s.clone() } else { json!({"stepId":i,"nodeKind":"agent","hasSandbox":false,"hasContainer":false,"hasRemotePlacement":false,"pluginAuth":"builtinCatalog","resolvedStall":projection(resolve_stall_recovery(None,None,None,None)),"transitions":[]}) }).collect::<Vec<_>>()}});
    workflow(&wf)
}

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Core.WorkflowValidate",
        function: "stepValid",
        kind: AdapterKind::Relational {
            call: step,
            relation: equal,
            why: "Validation of the isolated agent step in an otherwise valid workflow.",
        },
    },
    AdapterEntry {
        module: "Core.WorkflowValidate",
        function: "validateWorkflow",
        kind: AdapterKind::Direct { call: workflow },
    },
    AdapterEntry {
        module: "Core.WorkflowValidate",
        function: "overlay",
        kind: AdapterKind::Relational {
            call: overlay,
            relation: equal,
            why: "Fieldwise overlay is observed through resolve_stall_recovery, projecting Rust-only fields.",
        },
    },
    AdapterEntry {
        module: "Core.WorkflowValidate",
        function: "resolveStallPolicy",
        kind: AdapterKind::Direct { call: resolve },
    },
    AdapterEntry {
        module: "Core.WorkflowValidate",
        function: "builtInDefaults",
        kind: AdapterKind::Relational {
            call: defaults,
            relation: equal,
            why: "Built-in defaults are observed through resolve_stall_recovery, projecting Rust-only fields.",
        },
    },
    AdapterEntry {
        module: "Core.WorkflowValidate",
        function: "targetExists",
        kind: AdapterKind::Relational {
            call: target,
            relation: equal,
            why: "Target existence is observed through a single local transition in a valid workflow.",
        },
    },
    AdapterEntry {
        module: "Core.WorkflowValidate",
        function: "transitionValid",
        kind: AdapterKind::Relational {
            call: transition,
            relation: equal,
            why: "Each optional target is observed as a local transition in a valid workflow.",
        },
    },
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn approved_plugin_is_valid_until_policies_conflict() {
        let ids = vec!["plugin".to_owned()];
        let mut plugins = BTreeMap::from([("plugin".to_owned(), false)]);
        assert_eq!(
            validate_graph(&ids, "plugin", &[], None, &plugins).unwrap(),
            json!(true)
        );
        plugins.insert("plugin".to_owned(), true);
        assert_eq!(
            validate_graph(&ids, "plugin", &[], None, &plugins).unwrap(),
            json!(false)
        );
    }
}
