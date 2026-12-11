//! Host-bound write-intent workflow action.
use crate::workflow_plugin::{BuiltinWorkflow, composition::OwnerRoot};
use noko_memory::write_intent::{IntentReference, WriteIntentStore};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::{Value, json};
use std::path::PathBuf;

/// Explicit host grant for one workflow and one write-intent owner.
pub struct WriteIntentBuiltinWorkflow<'a> {
    pub root: PathBuf,
    pub owner_root: OwnerRoot,
    pub store_id: String,
    pub scope: String,
    pub workflow_id: WorkflowId,
    pub fallback: &'a dyn BuiltinWorkflow,
}
fn invalid() -> AdapterError {
    AdapterError("write intent storage failed; retain the journal-selected target".into())
}
fn resolve<'a>(path: &str, input: &'a Value) -> Result<&'a Value, AdapterError> {
    if path.is_empty()
        || !path
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.' | b'-'))
    {
        return Err(invalid());
    }
    let mut current = input;
    for (i, part) in path.split('.').enumerate() {
        if i == 0 && part == "input" {
            continue;
        }
        current = current.get(part).ok_or_else(invalid)?;
    }
    Ok(current)
}
fn render(value: &Value, input: &Value, depth: usize) -> Result<Value, AdapterError> {
    if depth > 64 {
        return Err(invalid());
    }
    match value {
        Value::String(text) => {
            let trimmed = text.trim();
            if let Some(inner) = trimmed
                .strip_prefix("{{")
                .and_then(|s| s.strip_suffix("}}"))
                && !inner.contains("{{")
                && !inner.contains("}}")
            {
                return Ok(resolve(inner.trim(), input)?.clone());
            }
            let mut rest = text.as_str();
            let mut output = String::new();
            while let Some(start) = rest.find("{{") {
                output.push_str(&rest[..start]);
                let tail = &rest[start + 2..];
                let end = tail.find("}}").ok_or_else(invalid)?;
                let value = resolve(tail[..end].trim(), input)?;
                match value {
                    Value::Null => (),
                    Value::String(s) => output.push_str(s),
                    _ => {
                        let mut value = value.clone();
                        value.sort_all_objects();
                        output.push_str(&value.to_string());
                    }
                }
                rest = &tail[end + 2..];
            }
            output.push_str(rest);
            Ok(Value::String(output))
        }
        Value::Array(a) => Ok(Value::Array(
            a.iter()
                .map(|v| render(v, input, depth + 1))
                .collect::<Result<_, _>>()?,
        )),
        Value::Object(o) => Ok(Value::Object(
            o.iter()
                .map(|(k, v)| Ok((k.clone(), render(v, input, depth + 1)?)))
                .collect::<Result<_, AdapterError>>()?,
        )),
        _ => Ok(value.clone()),
    }
}

fn keys(value: &Value, expected: &[&str]) -> bool {
    value
        .as_object()
        .is_some_and(|o| o.len() == expected.len() && expected.iter().all(|k| o.contains_key(*k)))
}
impl BuiltinWorkflow for WriteIntentBuiltinWorkflow<'_> {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id == "noko/write-intent-store" {
            Box::pin(async { Err(invalid()) })
        } else {
            self.fallback.execute(id, request)
        }
    }
    fn execute_authored<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id == "noko/write-intent-store" {
            Box::pin(async { Err(invalid()) })
        } else {
            self.fallback.execute_authored(id, request, authored)
        }
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_at_root(
            id,
            request,
            authored,
            workflow_id,
            self.owner_root.as_path(),
        )
    }
}

impl WriteIntentBuiltinWorkflow<'_> {
    /// Execute using a host-selected physical root while validating authored coordinates.
    pub(crate) fn execute_at_root<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
        physical_root: &'a std::path::Path,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id != "noko/write-intent-store" {
            return self
                .fallback
                .execute_for_workflow(id, request, authored, workflow_id);
        }
        Box::pin(async move {
            if workflow_id != &self.workflow_id
                || request.cancel.is_cancelled()
                || authored.version.is_some_and(|v| v != "1")
            {
                return Err(invalid());
            }
            let config = render(
                &Value::Object(authored.config.cloned().ok_or_else(invalid)?),
                &request.input,
                0,
            )?;
            let storage = config.get("storage").ok_or_else(invalid)?;
            let scope = &self.scope;
            if !keys(storage, &["rootDirectory", "storeId", "scope"])
                || storage.get("rootDirectory").and_then(Value::as_str) != self.root.to_str()
                || storage.get("storeId").and_then(Value::as_str) != Some(&self.store_id)
                || storage.get("scope").and_then(Value::as_str) != Some(scope.as_str())
            {
                return Err(invalid());
            }
            // Bind the store to the workflow within the host-selected owner root.
            let identity = serde_json::to_vec(&[
                self.workflow_id.as_str(),
                self.store_id.as_str(),
                scope.as_str(),
            ])
            .map_err(|_| invalid())?;
            let store_id = format!("intent-{}", noko_memory::digest::sha256_hex(&identity));
            let store = WriteIntentStore::new(physical_root.to_path_buf(), store_id, scope.clone());
            let output = match config.get("action").and_then(Value::as_str) {
                Some("stage")
                    if keys(
                        &config,
                        &[
                            "action",
                            "storage",
                            "key",
                            "serializedJSON",
                            "selectedReference",
                        ],
                    ) =>
                {
                    let key = config
                        .get("key")
                        .and_then(Value::as_str)
                        .ok_or_else(invalid)?;
                    let payload = config
                        .get("serializedJSON")
                        .and_then(Value::as_str)
                        .ok_or_else(invalid)?;
                    let selected = config.get("selectedReference").ok_or_else(invalid)?;
                    let selected: Option<IntentReference> = if selected.is_null() {
                        None
                    } else {
                        Some(serde_json::from_value(selected.clone()).map_err(|_| invalid())?)
                    };
                    json!({"reference":store.stage(key,payload,selected.as_ref()).map_err(|_| invalid())?})
                }
                Some("load") if keys(&config, &["action", "storage", "reference"]) => {
                    let reference = serde_json::from_value(
                        config.get("reference").ok_or_else(invalid)?.clone(),
                    )
                    .map_err(|_| invalid())?;
                    let value = store.load(&reference).map_err(|_| invalid())?;
                    json!({"found":value.is_some(),"serializedJSON":value})
                }
                Some("clear")
                    if keys(&config, &["action", "storage", "released"])
                        && config.get("released") == Some(&Value::Bool(true)) =>
                {
                    store.clear().map_err(|_| invalid())?;
                    json!({"cleared":true})
                }
                _ => return Err(invalid()),
            };
            Ok(NodeOutcome { output })
        })
    }
}

#[cfg(test)]
mod ordering_tests {
    use super::*;

    #[test]
    fn interpolated_json_uses_feature_off_order() {
        let input: Value = serde_json::from_str(r#"{"item":{"z":1,"a":{"z":2,"a":3}}}"#).unwrap();
        assert_eq!(
            render(&Value::String("item={{input.item}}".into()), &input, 0).unwrap(),
            Value::String("item={\"a\":{\"a\":3,\"z\":2},\"z\":1}".into())
        );
    }
}
