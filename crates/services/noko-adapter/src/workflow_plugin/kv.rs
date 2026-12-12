//! SQLite-backed KV operations bound to a host-owned workflow and store.
use super::BuiltinWorkflow;
use super::composition::OwnerKvStore;
use noko_memory::kvstore::KvRecord;
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::{Map, Value, json};
use std::collections::BTreeSet;

const MAX_VALUE_BYTES: usize = 1_000_000;
const MAX_LIST: usize = 100;

/// A host-created binding. The store and grants are never obtained from workflow input.
pub struct KvBuiltinWorkflow<'a> {
    pub store: OwnerKvStore,
    pub workflow_id: WorkflowId,
    pub allowed_scopes: BTreeSet<String>,
    pub fallback: &'a dyn BuiltinWorkflow,
}
fn is_kv(id: &str) -> bool {
    matches!(
        id,
        "noko/kv-set"
            | "noko/kv-get"
            | "noko/kv-delete"
            | "noko/kv-list"
            | "noko/collection-checkpoint"
            | "noko/page-state"
    )
}
fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized KV operation".into())
}
struct Budget(usize);
impl std::io::Write for Budget {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0 = self
            .0
            .checked_sub(bytes.len())
            .ok_or_else(|| std::io::Error::other("KV size limit"))?;
        Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}
fn charge(value: &Value, budget: &mut Budget) -> Result<(), AdapterError> {
    serde_json::to_writer(budget, value).map_err(|_| invalid())
}
fn render(
    value: &Value,
    input: &Value,
    depth: usize,
    budget: &mut Budget,
) -> Result<Value, AdapterError> {
    if depth > 64 {
        return Err(invalid());
    }
    match value {
        Value::String(text) if text.contains("{{") || text.contains("}}") => {
            let path = text
                .trim()
                .strip_prefix("{{")
                .and_then(|s| s.strip_suffix("}}"))
                .ok_or_else(invalid)?
                .trim();
            let mut parts = path.split('.');
            let first = parts.next().filter(|p| !p.is_empty()).ok_or_else(invalid)?;
            let mut found = if first == "input" {
                input
            } else {
                input.get(first).ok_or_else(invalid)?
            };
            for part in parts {
                if part.is_empty() {
                    return Err(invalid());
                }
                found = found.get(part).ok_or_else(invalid)?;
            }
            charge(found, budget)?;
            Ok(found.clone())
        }
        Value::Array(items) => items
            .iter()
            .map(|v| render(v, input, depth + 1, budget))
            .collect::<Result<Vec<_>, _>>()
            .map(Value::Array),
        Value::Object(items) => items
            .iter()
            .map(|(k, v)| {
                serde_json::to_writer(&mut *budget, k).map_err(|_| invalid())?;
                Ok((k.clone(), render(v, input, depth + 1, budget)?))
            })
            .collect::<Result<Map<_, _>, AdapterError>>()
            .map(Value::Object),
        _ => {
            charge(value, budget)?;
            Ok(value.clone())
        }
    }
}
fn entry(record: &KvRecord, scope: &str) -> Value {
    json!({"scope":scope,"key":record.key,"value":record.value,"createdAt":record.created_at,"updatedAt":record.updated_at})
}
impl BuiltinWorkflow for KvBuiltinWorkflow<'_> {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if is_kv(id) {
            return Box::pin(async { Err(invalid()) });
        }
        self.fallback.execute(id, request)
    }
    fn execute_authored<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if is_kv(id) {
            return Box::pin(async { Err(invalid()) });
        }
        self.fallback.execute_authored(id, request, authored)
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if !is_kv(id) {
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
            if id == "noko/page-state" {
                return super::page_state::execute(
                    &self.store,
                    self.workflow_id.as_str(),
                    &self.allowed_scopes,
                    request,
                    authored,
                );
            }
            if id == "noko/collection-checkpoint" {
                return super::collection_checkpoint::execute(
                    &self.store,
                    self.workflow_id.as_str(),
                    &self.allowed_scopes,
                    request,
                    authored,
                );
            }
            let empty = Map::new();
            let config = authored.config.unwrap_or(&empty);
            let input = request.input.as_object().ok_or_else(invalid)?;
            charge(&request.input, &mut Budget(MAX_VALUE_BYTES))?;
            serde_json::to_writer(&mut Budget(MAX_VALUE_BYTES), config).map_err(|_| invalid())?;
            if [config, input].iter().any(|m| {
                m.contains_key("kvRoot") || m.contains_key("storeId") || m.contains_key("owner")
            }) {
                return Err(invalid());
            }
            let field = |key: &str| config.get(key).or_else(|| input.get(key));
            let default_scope = self.workflow_id.as_str();
            let scope = match field("scope") {
                None => default_scope,
                Some(Value::String(s)) if !s.is_empty() => s.as_str(),
                _ => return Err(invalid()),
            };
            if scope != default_scope && !self.allowed_scopes.contains(scope) {
                return Err(invalid());
            }
            let key = || {
                field("key")
                    .and_then(Value::as_str)
                    .filter(|k| {
                        !k.trim().is_empty()
                            && k.len() <= 1024
                            && !k.starts_with(super::page_state::KEY_PREFIX)
                    })
                    .ok_or_else(invalid)
            };
            let operation = id.strip_prefix("noko/kv-").ok_or_else(invalid)?;
            let output = match operation {
                "set" => {
                    let key = key()?;
                    let value = if let Some(template) = field("valueTemplate") {
                        render(template, &request.input, 0, &mut Budget(MAX_VALUE_BYTES))?
                    } else {
                        field("value").ok_or_else(invalid)?.clone()
                    };
                    if serde_json::to_vec(&value).map_err(|_| invalid())?.len() > MAX_VALUE_BYTES {
                        return Err(invalid());
                    }
                    let store = self.store.clone();
                    let owned_scope = scope.to_owned();
                    let owned_key = key.to_owned();
                    let owned_value = value.clone();
                    let cancel = request.cancel.clone();
                    let record = tokio::task::spawn_blocking(move || {
                        store.set_bounded_cancellable(
                            &owned_scope,
                            &owned_key,
                            &owned_value,
                            &chrono::Utc::now().to_rfc3339(),
                            MAX_VALUE_BYTES,
                            &cancel,
                        )
                    })
                    .await
                    .map_err(|_| invalid())?
                    .map_err(|_| invalid())?;
                    json!({"status":"ok","operation":operation,"scope":scope,"saved":true,"key":key,"value":value,"entry":entry(&record,scope)})
                }
                "get" => {
                    let key = key()?;
                    let store = self.store.clone();
                    let owned_scope = scope.to_owned();
                    let owned_key = key.to_owned();
                    let record = tokio::task::spawn_blocking(move || {
                        store.get_entry_bounded(&owned_scope, &owned_key, MAX_VALUE_BYTES)
                    })
                    .await
                    .map_err(|_| invalid())?
                    .map_err(|_| invalid())?;
                    let value = record
                        .as_ref()
                        .map(|r| &r.value)
                        .or_else(|| field("default"))
                        .cloned()
                        .unwrap_or(Value::Null);
                    let mut result = json!({"status":"ok","operation":operation,"scope":scope,"found":record.is_some(),"key":key,"value":value});
                    if let Some(record) = record {
                        result["entry"] = entry(&record, scope);
                    }
                    result
                }
                "delete" => {
                    let key = key()?;
                    let store = self.store.clone();
                    let owned_scope = scope.to_owned();
                    let owned_key = key.to_owned();
                    let cancel = request.cancel.clone();
                    let deleted = tokio::task::spawn_blocking(move || {
                        store.delete_cancellable(&owned_scope, &owned_key, &cancel)
                    })
                    .await
                    .map_err(|_| invalid())?
                    .map_err(|_| invalid())?;
                    json!({"status":"ok","operation":operation,"scope":scope,"deleted":deleted,"key":key})
                }
                "list" => {
                    let prefix = match field("keyPrefix") {
                        None => "",
                        Some(Value::String(s)) => s,
                        _ => return Err(invalid()),
                    };
                    let number = |name: &str, default: usize| -> Result<usize, AdapterError> {
                        match field(name) {
                            None => Ok(default),
                            Some(v) => v
                                .as_u64()
                                .and_then(|v| usize::try_from(v).ok())
                                .ok_or_else(invalid),
                        }
                    };
                    let limit = number("limit", MAX_LIST)?;
                    let offset = number("offset", 0)?;
                    if !(1..=MAX_LIST).contains(&limit) || offset > 100_000 {
                        return Err(invalid());
                    }
                    let records = self
                        .store
                        .list_bounded(scope, prefix, limit, offset, MAX_VALUE_BYTES)
                        .map_err(|_| invalid())?;
                    let entries: Vec<_> = records.iter().map(|r| entry(r, scope)).collect();
                    let keys: Vec<_> = records.iter().map(|r| &r.key).collect();
                    json!({"status":"ok","operation":operation,"scope":scope,"count":records.len(),"entries":entries,"keys":keys,"limit":limit,"offset":offset})
                }
                _ => return Err(invalid()),
            };
            charge(&output, &mut Budget(MAX_VALUE_BYTES * 4))?;
            Ok(NodeOutcome { output })
        })
    }
}
