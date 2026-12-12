//! Workflow-scoped Home Assistant authority and bounded REST execution.
use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method, header};
use noko_adapter::workflow_plugin::{BuiltinWorkflow, data::render_config};
use noko_ai_agents::driver::httpturn::{HttpRequest, HttpxTransport, StreamingHttpTransport};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::{Map, Value, json};
use std::{collections::BTreeSet, sync::Arc, time::Duration};

const MAX: usize = 8_000_000;
const MAX_STATES: usize = 500;

/// Authority supplied by the server owner, scoped to one catalog workflow.
#[derive(Clone)]
pub struct HomeAssistantGrant {
    pub origin: String,
    pub credential: String,
    pub entities: BTreeSet<String>,
    pub services: BTreeSet<String>,
    pub allow_config: bool,
    pub timeout: Duration,
}
impl HomeAssistantGrant {
    pub(super) fn valid(&self) -> bool {
        let Ok(url) = url::Url::parse(&self.origin) else {
            return false;
        };
        matches!(url.scheme(), "http" | "https")
            && url.host_str().is_some()
            && url.username().is_empty()
            && url.password().is_none()
            && url.query().is_none()
            && url.fragment().is_none()
            && url.path() == "/"
            && !self.credential.is_empty()
            && HeaderValue::from_str(&format!("Bearer {}", self.credential)).is_ok()
            && !self.timeout.is_zero()
            && self.entities.len() <= 256
            && self.services.len() <= 256
            && self.entities.iter().all(|e| entity(e))
            && self.services.iter().all(|s| pair(s, 64))
    }
}
pub(super) struct HomeAssistantHost {
    pub workflow_id: WorkflowId,
    pub grant: HomeAssistantGrant,
    pub fallback: Arc<dyn BuiltinWorkflow>,
}
fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized home-assistant request".into())
}
fn failure() -> AdapterError {
    AdapterError("home-assistant request failed; write outcome may be unknown".into())
}
fn ident(s: &str, max: usize) -> bool {
    !s.is_empty()
        && s.len() <= max
        && s.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
}
fn pair(s: &str, second: usize) -> bool {
    s.split_once('.')
        .is_some_and(|(a, b)| ident(a, 64) && ident(b, second))
}
fn entity(s: &str) -> bool {
    pair(s, 255)
}
fn strings(v: &Value) -> Result<Vec<&str>, AdapterError> {
    match v {
        Value::String(s) => Ok(s.split(',').map(str::trim).collect()),
        Value::Array(a) => a
            .iter()
            .map(|v| v.as_str().map(str::trim).ok_or_else(invalid))
            .collect(),
        _ => Err(invalid()),
    }
}
fn object(o: &Map<String, Value>, key: &str) -> Result<Map<String, Value>, AdapterError> {
    match o.get(key) {
        None | Some(Value::Null) => Ok(Map::new()),
        Some(Value::Object(v)) => Ok(v.clone()),
        _ => Err(invalid()),
    }
}
fn field<'a>(o: &'a Map<String, Value>, k: &str) -> Result<&'a str, AdapterError> {
    o.get(k)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(invalid)
}
fn bounded_integer(
    o: &Map<String, Value>,
    k: &str,
    default: u64,
    max: u64,
) -> Result<u64, AdapterError> {
    match o.get(k) {
        None => Ok(default),
        Some(v) => v
            .as_u64()
            .filter(|n| *n > 0 && *n <= max)
            .ok_or_else(invalid),
    }
}
fn redact(v: &mut Value, token: &str) {
    match v {
        Value::String(s) => *s = s.replace(token, "[REDACTED]"),
        Value::Array(a) => a.iter_mut().for_each(|v| redact(v, token)),
        Value::Object(o) => {
            let old = std::mem::take(o);
            for (k, mut v) in old {
                redact(&mut v, token);
                o.insert(k.replace(token, "[REDACTED]"), v);
            }
        }
        _ => {}
    }
}
impl BuiltinWorkflow for HomeAssistantHost {
    fn supports_step_timeout(
        &self,
        workflow_id: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        self.fallback.supports_step_timeout(workflow_id, target)
    }
    fn step_teardown_verified(
        &self,
        workflow_id: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        self.fallback.step_teardown_verified(workflow_id, target)
    }
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(invalid()) })
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if id != "noko/home-assistant-read" && id != "noko/home-assistant-write" {
                return self
                    .fallback
                    .execute_for_workflow(id, request, authored, workflow_id)
                    .await;
            }
            if workflow_id != &self.workflow_id
                || request.cancel.is_cancelled()
                || !request.attachments.is_empty()
                || authored.version.is_some_and(|v| v != "1")
            {
                return Err(invalid());
            }
            let config = render_config(id, authored.config.ok_or_else(invalid)?, &request.input)
                .map_err(|_| invalid())?;
            if config.keys().any(|k| k != "options" && k != "context") {
                return Err(invalid());
            }
            let options = config
                .get("options")
                .and_then(Value::as_object)
                .ok_or_else(invalid)?;
            let operation = field(options, "operation")?;
            let write = id == "noko/home-assistant-write";
            let allowed: &[&str] = if write {
                &[
                    "operation",
                    "domain",
                    "service",
                    "target",
                    "data",
                    "timeoutSeconds",
                ]
            } else {
                &[
                    "operation",
                    "entityId",
                    "entityIds",
                    "domain",
                    "limit",
                    "timeoutSeconds",
                ]
            };
            if options.keys().any(|k| !allowed.contains(&k.as_str())) {
                return Err(invalid());
            }
            let timeout = Duration::from_secs(bounded_integer(options, "timeoutSeconds", 10, 120)?)
                .min(self.grant.timeout);
            let mut result = json!({"operation":operation});
            let mut when = Map::new();
            when.insert("always".into(), Value::Bool(true));
            let (method, path, body) = if write {
                if operation != "service" {
                    return Err(invalid());
                }
                let domain = field(options, "domain")?;
                let service = field(options, "service")?;
                if !ident(domain, 64)
                    || !ident(service, 64)
                    || !self.grant.services.contains(&format!("{domain}.{service}"))
                {
                    return Err(invalid());
                }
                let target = object(options, "target")?;
                let mut data = object(options, "data")?;
                if target.keys().any(|k| data.contains_key(k)) {
                    return Err(invalid());
                }
                for (k, v) in target {
                    data.insert(k, v);
                }
                if ["device_id", "area_id", "floor_id", "label_id"]
                    .iter()
                    .any(|k| data.contains_key(*k))
                {
                    return Err(invalid());
                }
                let ids = strings(data.get("entity_id").ok_or_else(invalid)?)?;
                if ids.is_empty()
                    || ids.len() > 256
                    || ids
                        .iter()
                        .any(|e| !entity(e) || !self.grant.entities.contains(*e))
                {
                    return Err(invalid());
                }
                result["request"] = json!({"domain":domain,"service":service,"body":data});
                (
                    Method::POST,
                    format!("/api/services/{domain}/{service}"),
                    Some(Value::Object(data)),
                )
            } else {
                match operation {
                    "state" => {
                        let id = field(options, "entityId")?;
                        if !entity(id) || !self.grant.entities.contains(id) {
                            return Err(invalid());
                        }
                        result["entityId"] = json!(id);
                        (Method::GET, format!("/api/states/{id}"), None)
                    }
                    "states" => {
                        if let Some(ids) = options.get("entityIds") {
                            let ids = strings(ids)?;
                            if ids.len() > MAX_STATES
                                || ids
                                    .iter()
                                    .any(|e| !entity(e) || !self.grant.entities.contains(*e))
                            {
                                return Err(invalid());
                            }
                        }
                        if let Some(domain) = options.get("domain")
                            && !domain.as_str().is_some_and(|domain| ident(domain, 64))
                        {
                            return Err(invalid());
                        }
                        bounded_integer(options, "limit", MAX_STATES as u64, MAX_STATES as u64)?;
                        (Method::GET, "/api/states".into(), None)
                    }
                    "config" if self.grant.allow_config => {
                        (Method::GET, "/api/config".into(), None)
                    }
                    _ => return Err(invalid()),
                }
            };
            let mut headers = HeaderMap::new();
            headers.insert(
                header::AUTHORIZATION,
                HeaderValue::from_str(&format!("Bearer {}", self.grant.credential))
                    .map_err(|_| invalid())?,
            );
            headers.insert(header::ACCEPT, HeaderValue::from_static("application/json"));
            let bytes = if let Some(mut body) = body {
                body.sort_all_objects();
                headers.insert(
                    header::CONTENT_TYPE,
                    HeaderValue::from_static("application/json"),
                );
                serde_json::to_vec(&body).map_err(|_| invalid())?
            } else {
                Vec::new()
            };
            if bytes.len() > MAX {
                return Err(invalid());
            }
            let req = HttpRequest {
                method,
                url: format!("{}{}", self.grant.origin.trim_end_matches('/'), path),
                headers,
                body: Bytes::from(bytes),
                timeout: Some(timeout),
            };
            let response = tokio::time::timeout(
                timeout,
                HttpxTransport::new().send_buffered(req, MAX as u64, &request.cancel),
            )
            .await
            .map_err(|_| failure())?
            .map_err(|_| failure())?;
            if !(200..300).contains(&response.status) {
                return Err(failure());
            }
            let mut value: Value = serde_json::from_slice(&response.body).map_err(|_| failure())?;
            redact(&mut value, &self.grant.credential);
            match operation {
                "state" => {
                    let state = value.as_object().ok_or_else(failure)?;
                    if state.get("entity_id").and_then(Value::as_str)
                        != options.get("entityId").and_then(Value::as_str)
                    {
                        return Err(failure());
                    }
                    if let Some(s) = state.get("state").and_then(Value::as_str) {
                        let label: String = s
                            .to_lowercase()
                            .chars()
                            .take(64)
                            .map(|c| {
                                if c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_' {
                                    c
                                } else {
                                    '_'
                                }
                            })
                            .collect();
                        if !label.is_empty() {
                            when.insert(format!("state_{label}"), Value::Bool(true));
                        }
                    }
                    result["state"] = value;
                }
                "states" => {
                    let list = value.as_array().ok_or_else(failure)?;
                    let wanted = options.get("entityIds").map(strings).transpose()?;
                    let domain = options.get("domain").and_then(Value::as_str);
                    let filtered: Vec<_> = list
                        .iter()
                        .filter(|v| {
                            v.get("entity_id")
                                .and_then(Value::as_str)
                                .is_some_and(|id| {
                                    self.grant.entities.contains(id)
                                        && wanted.as_ref().is_none_or(|w| w.contains(&id))
                                        && domain.is_none_or(|d| id.starts_with(&format!("{d}.")))
                                })
                        })
                        .cloned()
                        .collect();
                    let limit =
                        bounded_integer(options, "limit", MAX_STATES as u64, MAX_STATES as u64)?
                            as usize;
                    result["matched"] = json!(filtered.len());
                    result["count"] = json!(filtered.len().min(limit));
                    result["truncated"] = json!(filtered.len() > limit);
                    result["states"] = json!(filtered.into_iter().take(limit).collect::<Vec<_>>());
                }
                "config" => result["config"] = value,
                "service" => {
                    let states: Vec<_> = value
                        .as_array()
                        .cloned()
                        .unwrap_or_default()
                        .into_iter()
                        .filter(|v| {
                            v.get("entity_id")
                                .and_then(Value::as_str)
                                .is_some_and(|id| self.grant.entities.contains(id))
                        })
                        .collect();
                    result["changedCount"] = json!(states.len());
                    result["changedStates"] =
                        json!(states.into_iter().take(MAX_STATES).collect::<Vec<_>>());
                }
                _ => return Err(invalid()),
            }
            let mut payload = json!({"homeAssistant":result});
            if let Some(context) = config.get("context") {
                payload["context"] = context.clone();
            }
            redact(&mut payload, &self.grant.credential);
            let output = json!({"when":when,"payload":payload});
            if serde_json::to_vec(&output).map_err(|_| invalid())?.len() > MAX {
                return Err(invalid());
            }
            Ok(NodeOutcome { output })
        })
    }
}
