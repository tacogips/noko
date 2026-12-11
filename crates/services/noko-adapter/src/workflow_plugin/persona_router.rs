//! Deterministic routing over a host-bound inbound event and catalog grants.
use std::{collections::BTreeSet, sync::Arc};

use icu_normalizer::ComposingNormalizer;
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::{Value, json};

use super::BuiltinWorkflow;

/// A persona selected by the trusted host from its catalog for this scope.
#[derive(Clone, Debug)]
pub struct RouterPersonaGrant {
    pub id: String,
    pub scope: String,
}

/// Event and caller authority supplied by the host, never by authored input.
/// The Phase 7 event provider must construct this for each authenticated event.
#[derive(Clone, Debug)]
pub struct RouterGrant {
    pub workflow_id: WorkflowId,
    pub caller: String,
    /// Exact operation bound to this authenticated inbound event.
    pub operation_id: String,
    pub event_scope: String,
    pub event_text: String,
    pub personas: Vec<RouterPersonaGrant>,
}

/// Wrap an existing built-in host with the inbound-only router capability.
pub struct PersonaRouterBuiltin {
    pub grant: Option<RouterGrant>,
    pub fallback: Arc<dyn BuiltinWorkflow>,
}

fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized persona routing".into())
}
fn identifier(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"-_.".contains(&c))
}
fn normalize(s: &str) -> String {
    ComposingNormalizer::new_nfkc()
        .normalize(s.trim())
        .chars()
        .flat_map(char::to_lowercase)
        .collect()
}
fn route(
    grant: &RouterGrant,
    request: &PluginExecutionRequest,
    authored: PluginAuthoredContext<'_>,
    workflow: &WorkflowId,
) -> Result<NodeOutcome, AdapterError> {
    if request.cancel.is_cancelled()
        || workflow != &grant.workflow_id
        || !(identifier(&grant.caller) || grant.caller == noko_workflow::LOCAL_OWNER)
        || !identifier(&grant.operation_id)
        || request.operation_id != grant.operation_id
        || !identifier(&grant.event_scope)
        || grant.event_text.len() > 16384
        || grant.personas.is_empty()
        || grant.personas.len() > 64
        || authored.version.is_some_and(|v| v != "1")
    {
        return Err(invalid());
    }
    let config = authored.config.ok_or_else(invalid)?;
    if config
        .keys()
        .any(|k| !["personas", "defaultPersonaId"].contains(&k.as_str()))
    {
        return Err(invalid());
    }
    let values = config
        .get("personas")
        .and_then(Value::as_array)
        .filter(|v| !v.is_empty() && v.len() <= 64)
        .ok_or_else(invalid)?;
    let grants: BTreeSet<_> = grant.personas.iter().map(|p| p.id.as_str()).collect();
    if grants.len() != grant.personas.len()
        || grant
            .personas
            .iter()
            .any(|p| !identifier(&p.id) || p.scope != grant.event_scope)
    {
        return Err(invalid());
    }
    let mut seen = BTreeSet::new();
    let mut personas = Vec::new();
    for value in values {
        let obj = value.as_object().ok_or_else(invalid)?;
        if obj
            .keys()
            .any(|k| !["id", "name", "aliases"].contains(&k.as_str()))
        {
            return Err(invalid());
        }
        let id = obj
            .get("id")
            .and_then(Value::as_str)
            .filter(|s| identifier(s) && grants.contains(s))
            .ok_or_else(invalid)?;
        if !seen.insert(id) {
            return Err(invalid());
        }
        let mut aliases = vec![id];
        if let Some(name) = obj.get("name") {
            aliases.push(name.as_str().ok_or_else(invalid)?);
        }
        if let Some(alias_values) = obj.get("aliases") {
            let list = alias_values
                .as_array()
                .filter(|a| a.len() <= 32)
                .ok_or_else(invalid)?;
            for alias in list {
                aliases.push(alias.as_str().ok_or_else(invalid)?);
            }
        }
        let mut normalized = Vec::new();
        for alias in aliases {
            if alias.len() > 256 {
                return Err(invalid());
            }
            let value = normalize(alias);
            if value.is_empty() || value.len() > 1024 {
                return Err(invalid());
            }
            normalized.push(value);
        }
        personas.push((id, normalized));
    }
    let default = match config.get("defaultPersonaId") {
        Some(value) => value
            .as_str()
            .filter(|id| seen.contains(id))
            .ok_or_else(invalid)?,
        None => personas[0].0,
    };
    let text = normalize(&grant.event_text);
    if text.len() > 65536 {
        return Err(invalid());
    }
    let mut matched: Option<(usize, &str)> = None;
    for (id, aliases) in &personas {
        for alias in aliases {
            if let Some(pos) = text.find(alias) {
                let candidate = (pos, *id);
                if matched.is_none_or(|previous| candidate < previous) {
                    matched = Some(candidate);
                }
            }
        }
    }
    let target = matched.map_or(default, |(_, id)| id);
    let mut output = json!({"status":"ok", "addon":"noko/chat-persona-router", "target":target,
        "reason": if target == default { "No persona alias matched, so the default persona was selected." } else { "Persona alias matched the incoming chat text." }, "always":true});
    let object = output.as_object_mut().ok_or_else(invalid)?;
    let mut when = serde_json::Map::new();
    when.insert("always".into(), Value::Bool(true));
    for id in seen {
        let key = format!("target_{id}");
        let value = Value::Bool(id == target);
        object.insert(key.clone(), value.clone());
        when.insert(key, value);
    }
    Ok(NodeOutcome {
        output: json!({"when": when, "payload": output}),
    })
}
impl BuiltinWorkflow for PersonaRouterBuiltin {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id == "noko/chat-persona-router" {
            return Box::pin(async { Err(invalid()) });
        }
        self.fallback.execute(id, request)
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id != "noko/chat-persona-router" {
            return self
                .fallback
                .execute_for_workflow(id, request, authored, workflow);
        }
        Box::pin(async move {
            route(
                self.grant.as_ref().ok_or_else(invalid)?,
                request,
                authored,
                workflow,
            )
        })
    }
}
