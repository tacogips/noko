//! Local execution of validated event rules.
//!
//! Inbound persona-router authority is deferred to IMPL-11 until a trusted
//! production grant provider exists. Only exact-receipt chat replies are granted.
use std::{
    path::PathBuf,
    sync::{Arc, OnceLock, RwLock},
};

use noko_events::{
    DispatchFuture, DispatchOutcome, EventDispatcher, EventEnvelope, EventRule, EventSourceSpec,
};
use noko_graphql::{
    execution::{ExecuteWorkflowInput, LaunchControls, TrustedInboundEvent},
    registry::WorkflowJsonObject,
};
use noko_registry::catalog::WorkflowScope;
use serde_json::{Value, json};

use super::{
    Composition, chat,
    execution::{
        build::{self, LocalExecutionConfig},
        host_overrides::{HostOverrides, InboundGrant, ServePlugins},
        owner::local_owner,
        resolve,
    },
    session_store::LocalSessionStore,
};

pub(crate) struct LocalEventDispatcher {
    pub ctx: Arc<Composition>,
    pub sources: Vec<EventSourceSpec>,
    pub definition_dir: Option<PathBuf>,
    pub session_store: Option<PathBuf>,
    pub artifact_root: Option<PathBuf>,
    pub scenario: Option<PathBuf>,
    pub scope: WorkflowScope,
    pub read_only: bool,
    pub allow_reply: bool,
    pub replay_nonce: Option<[u8; 16]>,
    pub serve_plugins: Arc<OnceLock<ServePlugins>>,
    pub reply_environment: RwLock<noko_sandbox::EnvMap>,
}

impl EventDispatcher for LocalEventDispatcher {
    fn set_environment(&self, values: &std::collections::BTreeMap<String, Option<String>>) {
        if let Ok(mut environment) = self.reply_environment.write() {
            *environment = values
                .iter()
                .filter_map(|(key, value)| value.as_ref().map(|value| (key.clone(), value.clone())))
                .collect();
        }
    }
    fn receipt_id(&self, envelope: &EventEnvelope, rule: &EventRule) -> String {
        receipt_id_with_nonce(envelope, rule, self.replay_nonce.as_ref())
    }

    fn dispatch<'a>(
        &'a self,
        envelope: &'a EventEnvelope,
        rule: &'a EventRule,
    ) -> DispatchFuture<'a> {
        Box::pin(async move {
            if self.read_only {
                return Ok(DispatchOutcome::Skipped {
                    reason: "read-only".into(),
                });
            }
            let outcome = self.launch(envelope, rule).await;
            Ok(match outcome {
                Ok(session_id) => DispatchOutcome::Dispatched { session_id },
                Err(reason) => DispatchOutcome::Failed {
                    reason: reason.into(),
                },
            })
        })
    }
}

impl LocalEventDispatcher {
    async fn launch(
        &self,
        event: &EventEnvelope,
        rule: &EventRule,
    ) -> Result<String, &'static str> {
        noko_events::validate::validate_envelope(event).map_err(|_| "invalid event envelope")?;
        let source = self
            .sources
            .iter()
            .find(|s| s.id() == event.source_id && rule.source == event.source_id)
            .ok_or("event source does not match rule")?;
        let selected = resolve::resolve(
            resolve::classify(
                &rule.workflow,
                self.definition_dir.as_deref(),
                &self.ctx.cwd,
            ),
            &self.ctx.cwd,
            &self.ctx.app_root,
            self.scope,
        )
        .map_err(|_| "workflow resolution failed")?;
        let owner = local_owner().id().to_owned();
        let receipt = self.receipt_id(event, rule);
        let reply_environment = self
            .reply_environment
            .read()
            .map_err(|_| "reply authority unavailable")?
            .clone();
        let (inbound, grant) = inbound_grant(
            self.allow_reply,
            event,
            rule,
            source,
            &reply_environment,
            &owner,
            receipt,
            selected.origin,
            selected.id,
        )?;
        let rendered = render(
            &rule.input_template,
            &json!({"event": event, "source": source, "binding": rule}),
        )
        .ok_or("invalid input template")?;
        let variables =
            WorkflowJsonObject::new(rendered).ok_or("input template must be an object")?;
        let overrides = execution_overrides(&self.serve_plugins, grant);
        let store = LocalSessionStore::open(self.session_store.as_deref(), &self.ctx)
            .map_err(|_| "session store unavailable")?;
        let (execution, workflow_name, _) = build::build_with_overrides(
            &self.ctx,
            LocalExecutionConfig {
                working_dir: self.ctx.cwd.clone(),
                store,
                artifact_root: self
                    .artifact_root
                    .clone()
                    .unwrap_or_else(|| self.ctx.app_root.join("artifacts")),
                scenario: self.scenario.clone(),
                workflow_ref: resolve::classify(
                    &rule.workflow,
                    self.definition_dir.as_deref(),
                    &self.ctx.cwd,
                ),
                scope: self.scope,
            },
            &overrides,
        )
        .await
        .map_err(|error| match error {
            build::BuildError::Rejected(rejection)
                if rejection.code == "PERSONA_ROUTER_UNAVAILABLE" =>
            {
                "PERSONA_ROUTER_UNAVAILABLE: inbound persona router authority is deferred"
            }
            _ => "workflow execution setup failed",
        })?;
        let trusted = execution
            .resolve_definition(&workflow_name)
            .map_err(|_| "workflow resolution failed")?;
        if requires_persona_router(&trusted.definition) {
            return Err("PERSONA_ROUTER_UNAVAILABLE: inbound persona router authority is deferred");
        }
        let input = ExecuteWorkflowInput {
            workflow_name,
            runtime_variables: Some(variables),
            instance_identity: None,
            node_patch: None,
            max_steps: None,
            max_concurrency: None,
            max_loop_iterations: None,
            disable_default_loop_guard: None,
            default_timeout_ms: None,
            bot_id: None,
            stall_recovery: None,
        };
        execution
            .launch_inbound(input, inbound, LaunchControls::default())
            .await
            .map(|p| p.session_id)
            .map_err(|e| match e.code.as_str() {
                "INVALID_EXECUTION" => "INVALID_EXECUTION: invalid execution",
                "INBOUND_RECEIPT_CONFLICT" => "INBOUND_RECEIPT_CONFLICT: receipt conflict",
                "INBOUND_RECEIPT_DUPLICATE" => "INBOUND_RECEIPT_DUPLICATE: duplicate receipt",
                "EXECUTION_FAILED" => "EXECUTION_FAILED: execution failed",
                _ => "other execution rejection",
            })
    }
}

pub(crate) fn requires_persona_router(
    definition: &noko_workflow::model::WorkflowDefinition,
) -> bool {
    use noko_workflow::model::NodeKind;

    let authored = definition.authored();
    authored
        .nodes
        .iter()
        .chain(&authored.node_registry)
        .any(|node| {
            let plugin = match &node.kind {
                NodeKind::Plugin(plugin) => Some(plugin),
                NodeKind::Registry(registry) => registry.plugin.as_ref(),
                _ => None,
            };
            plugin.is_some_and(|plugin| plugin.plugin_id.as_str() == "noko/chat-persona-router")
        })
}

fn execution_overrides(plugins: &OnceLock<ServePlugins>, grant: InboundGrant) -> HostOverrides {
    HostOverrides {
        inbound: Some(grant),
        serve_plugins: plugins.get().cloned(),
        ..Default::default()
    }
}

#[allow(clippy::too_many_arguments)]
fn inbound_grant(
    allow_reply: bool,
    event: &EventEnvelope,
    rule: &EventRule,
    source: &EventSourceSpec,
    env: &noko_sandbox::EnvMap,
    owner: &str,
    receipt: String,
    origin: String,
    workflow_id: noko_workflow::model::WorkflowId,
) -> Result<(TrustedInboundEvent, InboundGrant), &'static str> {
    let reply = if allow_reply {
        chat::reply_authority(event, rule, source, env, owner, &receipt)
            .map_err(|_| "reply authority unavailable")?
    } else {
        None
    };
    let inbound = TrustedInboundEvent {
        origin,
        workflow_id,
        receipt,
        caller: owner.to_owned(),
        tenant: event.source_id.clone(),
        scope: rule.id.clone(),
        text: event
            .payload
            .get("text")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned(),
        personas: vec![],
        reply: reply.as_ref().map(|authority| authority.reply.clone()),
    };
    Ok((
        inbound,
        InboundGrant {
            persona_router: None,
            chat_reply: reply,
        },
    ))
}

#[cfg(test)]
fn receipt_id(event: &EventEnvelope, rule: &EventRule) -> String {
    receipt_id_with_nonce(event, rule, None)
}

fn receipt_id_with_nonce(
    event: &EventEnvelope,
    rule: &EventRule,
    nonce: Option<&[u8; 16]>,
) -> String {
    let mut context = ring::digest::Context::new(&ring::digest::SHA256);
    for value in [&event.source_id, &event.event_id, &rule.id] {
        context.update(&(value.len() as u64).to_be_bytes());
        context.update(value.as_bytes());
    }
    if let Some(nonce) = nonce {
        context.update(nonce);
    }
    let digest = context.finish();
    let mut result = String::from("evt-");
    for byte in &digest.as_ref()[..16] {
        use std::fmt::Write;
        let _ = write!(result, "{byte:02x}");
    }
    result
}

fn render(value: &Value, context: &Value) -> Option<Value> {
    match value {
        Value::Object(map) => map
            .iter()
            .map(|(key, val)| Some((key.clone(), render(val, context)?)))
            .collect::<Option<serde_json::Map<_, _>>>()
            .map(Value::Object),
        Value::Array(items) => items
            .iter()
            .map(|v| render(v, context))
            .collect::<Option<Vec<_>>>()
            .map(Value::Array),
        Value::String(text) => {
            let mut rest = text.as_str();
            let mut out = String::new();
            while let Some(start) = rest.find("{{") {
                out.push_str(&rest[..start]);
                rest = &rest[start + 2..];
                let end = rest.find("}}")?;
                let key = rest[..end].trim();
                let selected = key
                    .split('.')
                    .try_fold(context, |value, part| value.get(part))?;
                if rest.len() + 2 == text.len() && end + 2 == rest.len() && start == 0 {
                    return Some(selected.clone());
                }
                match selected {
                    Value::String(s) => out.push_str(s),
                    other => out.push_str(&other.to_string()),
                }
                rest = &rest[end + 2..];
            }
            out.push_str(rest);
            Some(Value::String(out))
        }
        other => Some(other.clone()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inbound_persona_router_is_rejected_before_launch() {
        for nodes in [
            json!({"nodes":[{"id":"n", "kind":"plugin", "pluginId":"noko/chat-persona-router"}]}),
            json!({"nodeRegistry":[{"id":"n", "kind":"task", "plugin":{"pluginId":"noko/chat-persona-router"}}]}),
        ] {
            let mut workflow = json!({"id":"workflow"});
            workflow
                .as_object_mut()
                .unwrap()
                .extend(nodes.as_object().unwrap().clone());
            let authored = serde_json::from_value(workflow).unwrap();
            let definition =
                noko_workflow::model::WorkflowDefinition::materialize(authored).unwrap();
            assert!(requires_persona_router(&definition));
        }
    }

    #[test]
    fn reply_grant_requires_host_authorization() {
        let event = EventEnvelope {
            source_id: "source".into(),
            event_id: "event".into(),
            occurred_at: 0,
            payload: json!({"platform":"telegram", "channel":"123", "message_id":"456", "reply":{"destination":"forged", "capability":"forged"}}),
        };
        let rule = EventRule {
            id: "rule".into(),
            source: "source".into(),
            workflow: "workflow".into(),
            input_template: json!({}),
        };
        let source = serde_json::from_value(json!({"kind":"telegram", "id":"source", "base_url":"https://example.com", "token_env":"CHAT_TOKEN"})).unwrap();
        let env = [("CHAT_TOKEN".into(), "123:synthetic-token".into())]
            .into_iter()
            .collect();
        let build = |allowed| {
            inbound_grant(
                allowed,
                &event,
                &rule,
                &source,
                &env,
                "owner",
                "receipt".into(),
                "origin".into(),
                noko_workflow::model::WorkflowId::new("workflow").unwrap(),
            )
            .unwrap()
        };
        let (event, grant) = build(false);
        assert!(event.reply.is_none());
        assert!(grant.chat_reply.is_none());
        let (event, grant) = build(true);
        assert!(event.reply.is_some());
        assert!(grant.chat_reply.is_some());
    }

    #[test]
    fn serve_plugin_authority_is_used_for_execution() {
        let plugins = OnceLock::new();
        assert!(
            execution_overrides(&plugins, InboundGrant::default())
                .serve_plugins
                .is_none()
        );
        assert!(
            plugins
                .set(ServePlugins {
                    registry: noko_plugin::invocation::PluginInvocationRegistry::new(),
                    api_url: Some("http://127.0.0.1:1234".parse().unwrap())
                })
                .is_ok()
        );
        let overrides = execution_overrides(&plugins, InboundGrant::default());
        assert_eq!(
            overrides.serve_plugins.unwrap().api_url.unwrap().as_str(),
            "http://127.0.0.1:1234/"
        );
    }

    #[test]
    fn templates_preserve_json_types_and_interpolate_strings() {
        let context = json!({"event": {"payload": {"count": 3, "name": "Ada"}}});
        assert_eq!(
            render(
                &json!({"count":"{{ event.payload.count }}", "greeting":"hello {{event.payload.name}}"}),
                &context
            ),
            Some(json!({"count":3,"greeting":"hello Ada"}))
        );
        assert!(render(&json!("{{event.payload.missing}}"), &context).is_none());
        assert_eq!(
            render(&json!("{{a}}{{b}}"), &json!({"a":"", "b":3})),
            Some(json!("3"))
        );
    }

    #[test]
    fn receipt_separates_ambiguous_identifier_tuples() {
        let event = EventEnvelope {
            source_id: "a".into(),
            event_id: "bc".into(),
            payload: json!({}),
            occurred_at: 0,
        };
        let rule = EventRule {
            id: "d".into(),
            source: "a".into(),
            workflow: "w".into(),
            input_template: json!({}),
        };
        let mut other = event.clone();
        other.source_id = "ab".into();
        other.event_id = "c".into();
        assert_ne!(receipt_id(&event, &rule), receipt_id(&other, &rule));
        assert_eq!(receipt_id(&event, &rule).len(), 36);
    }
}
