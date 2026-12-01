//! Deterministic data operations driven by trusted host configuration.
//!
//! Authored node configuration is rendered once against application input.
//! Legacy providers supply already-rendered configuration and are responsible
//! for preserving literal application data and whole-input forwarding semantics.

mod canonical;
pub mod gather;
mod receipt;
pub(crate) mod transform_select;

use std::collections::HashSet;

use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    outputschema::{ValidationStatus, ValidatorOptions, validate_output},
};
use serde_json::{Map, Value, json};

use super::BuiltinWorkflow;

const MAX_BYTES: usize = 8_000_000;

/// Supplies the selected node's rendered configuration and version.
/// The provider is host-owned; workflow input itself is not a node configuration.
pub trait DataConfigProvider: Send + Sync {
    /// Resolve the rendered configuration for this invocation.
    fn configuration(
        &self,
        id: &str,
        request: &PluginExecutionRequest,
    ) -> Result<DataConfig, AdapterError>;
}

/// Host-rendered data operation configuration.
pub struct DataConfig {
    /// Optional declared add-on version.
    pub version: Option<String>,
    /// Rendered object configuration; schemas must remain literal.
    pub config: Map<String, Value>,
}

/// A family executor that delegates other built-ins to the next executor.
pub struct DataBuiltinWorkflow<'a> {
    /// Trusted configuration source.
    pub provider: &'a dyn DataConfigProvider,
    /// Executor for other families.
    pub fallback: &'a dyn BuiltinWorkflow,
}

impl BuiltinWorkflow for DataBuiltinWorkflow<'_> {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_configured(id, request, None)
    }

    fn execute_configured<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        configuration: Option<&'a Map<String, Value>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_authored(
            id,
            request,
            PluginAuthoredContext {
                version: None,
                config: configuration,
            },
        )
    }

    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a noko_workflow::model::WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if matches!(
            id,
            "noko/json-route"
                | "noko/json-compose"
                | "noko/array-batch"
                | "noko/json-transform"
                | "noko/array-select"
        ) {
            self.execute_authored(id, request, authored)
        } else {
            self.fallback
                .execute_for_workflow(id, request, authored, workflow_id)
        }
    }

    fn execute_authored<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if !matches!(
                id,
                "noko/json-route"
                    | "noko/json-compose"
                    | "noko/array-batch"
                    | "noko/json-transform"
                    | "noko/array-select"
            ) {
                return self.fallback.execute_authored(id, request, authored).await;
            }
            if request.cancel.is_cancelled() {
                return Err(AdapterError("plugin invocation cancelled".into()));
            }
            if authored.version.is_some_and(|version| version != "1") {
                return Err(invalid());
            }
            let config = match authored.config {
                Some(authored) => DataConfig {
                    version: None,
                    config: render_config(id, authored, &request.input)?,
                },
                None => self.provider.configuration(id, request)?,
            };
            if config.version.as_deref().is_some_and(|v| v != "1") {
                return Err(invalid());
            }
            let output = match id {
                "noko/json-route" => route(&config.config)?,
                "noko/json-compose" => compose(&config.config)?,
                "noko/array-batch" => batch(&config.config)?,
                "noko/json-transform" => {
                    transform_select::transform(&config.config, &|| request.cancel.is_cancelled())?
                }
                "noko/array-select" => {
                    transform_select::select(&config.config, &|| request.cancel.is_cancelled())?
                }
                _ => return Err(invalid()),
            };
            Ok(NodeOutcome { output })
        })
    }
}

// Render only authored syntax. Resolved application values are cloned without
// further traversal, so data containing template delimiters stays literal.
/// Render an authored configuration with bounded input substitution.
pub fn render_config(
    id: &str,
    authored: &Map<String, Value>,
    input: &Value,
) -> Result<Map<String, Value>, AdapterError> {
    let mut budget = Budget(
        if matches!(id, "noko/record-manifest" | "noko/snapshot-store") {
            64 * 1024 * 1024
        } else {
            MAX_BYTES
        },
    );
    budget.charge(2)?;
    let mut rendered = Map::new();
    for (index, (key, value)) in authored.iter().enumerate() {
        budget.charge(usize::from(index != 0) + 1)?;
        budget.charge_string(key)?;
        let output =
            if key == "jsonSchema" || (id == "noko/command-result" && key == "stdoutSchema") {
                budget.clone_value(value, 0)?
            } else if id == "noko/json-compose" && key == "payload" && is_whole_input(value) {
                let object = input.as_object().ok_or_else(invalid)?;
                budget.charge(2)?;
                let mut filtered = Map::new();
                for (key, value) in object.iter().filter(|(key, _)| {
                    !["_rielaInput", "upstream", "runtime"].contains(&key.as_str())
                }) {
                    budget.charge(usize::from(!filtered.is_empty()) + 1)?;
                    budget.charge_string(key)?;
                    filtered.insert(key.clone(), budget.clone_value(value, 1)?);
                }
                Value::Object(filtered)
            } else {
                render_value(value, input, &mut budget, 0)?
            };
        rendered.insert(key.clone(), output);
    }
    Ok(rendered)
}

fn is_whole_input(value: &Value) -> bool {
    value.as_str().is_some_and(|s| {
        s.trim()
            .strip_prefix("{{")
            .and_then(|s| s.strip_suffix("}}"))
            .is_some_and(|path| path.trim() == "input")
    })
}

// Capped serialization counts encoded bytes without allocating an encoded copy.
struct Budget(usize);
impl Budget {
    fn charge(&mut self, bytes: usize) -> Result<(), AdapterError> {
        self.0 = self.0.checked_sub(bytes).ok_or_else(invalid)?;
        Ok(())
    }
    fn charge_value(&mut self, value: &Value) -> Result<(), AdapterError> {
        serde_json::to_writer(&mut *self, value).map_err(|_| invalid())
    }
    fn charge_string(&mut self, value: &str) -> Result<(), AdapterError> {
        serde_json::to_writer(&mut *self, value).map_err(|_| invalid())
    }
    fn clone_value(&mut self, value: &Value, depth: usize) -> Result<Value, AdapterError> {
        check_depth(value, depth)?;
        self.charge_value(value)?;
        Ok(value.clone())
    }
}
impl std::io::Write for Budget {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.charge(bytes.len())
            .map_err(|_| std::io::Error::other("size limit"))?;
        Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}
fn check_depth(value: &Value, depth: usize) -> Result<(), AdapterError> {
    if depth > 128 {
        return Err(invalid());
    }
    match value {
        Value::Array(values) => {
            for value in values {
                check_depth(value, depth + 1)?;
            }
        }
        Value::Object(values) => {
            for value in values.values() {
                check_depth(value, depth + 1)?;
            }
        }
        _ => {}
    }
    Ok(())
}
fn render_value(
    value: &Value,
    input: &Value,
    budget: &mut Budget,
    depth: usize,
) -> Result<Value, AdapterError> {
    if depth > 128 {
        return Err(invalid());
    }
    match value {
        Value::String(text) if text.contains("{{") || text.contains("}}") => {
            let expression = text
                .trim()
                .strip_prefix("{{")
                .and_then(|s| s.strip_suffix("}}"))
                .ok_or_else(invalid)?
                .trim();
            if expression.is_empty()
                || !expression
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.' | b'-'))
            {
                return Err(invalid());
            }
            let mut path = expression.split('.');
            let first = path.next().ok_or_else(invalid)?;
            let mut resolved = if first == "input" {
                input
            } else {
                input.get(first).ok_or_else(invalid)?
            };
            for segment in path {
                if segment.is_empty() {
                    return Err(invalid());
                }
                resolved = resolved.get(segment).ok_or_else(invalid)?;
            }
            budget.clone_value(resolved, depth)
        }
        Value::Array(values) => {
            budget.charge(2)?;
            let mut result = Vec::new();
            for (index, value) in values.iter().enumerate() {
                budget.charge(usize::from(index != 0))?;
                result.push(render_value(value, input, budget, depth + 1)?);
            }
            Ok(Value::Array(result))
        }
        Value::Object(values) => {
            budget.charge(2)?;
            let mut result = Map::new();
            for (index, (key, value)) in values.iter().enumerate() {
                budget.charge(usize::from(index != 0) + 1)?;
                budget.charge_string(key)?;
                result.insert(key.clone(), render_value(value, input, budget, depth + 1)?);
            }
            Ok(Value::Object(result))
        }
        _ => budget.clone_value(value, depth),
    }
}

fn invalid() -> AdapterError {
    AdapterError("invalid bounded data operation".into())
}
fn allowed(config: &Map<String, Value>, keys: &[&str]) -> bool {
    config.keys().all(|key| keys.contains(&key.as_str()))
}
fn bounded(value: &Value) -> Result<(), AdapterError> {
    check_depth(value, 0)?;
    Budget(MAX_BYTES).charge_value(value)
}

/// Execute a rendered JSON route, returning the routing envelope.
pub fn route(config: &Map<String, Value>) -> Result<Value, AdapterError> {
    if !allowed(config, &["value", "cases", "payload"]) {
        return Err(invalid());
    }
    let value = config
        .get("value")
        .and_then(Value::as_str)
        .ok_or_else(invalid)?;
    let cases = config
        .get("cases")
        .and_then(Value::as_array)
        .ok_or_else(invalid)?;
    let payload = config
        .get("payload")
        .and_then(Value::as_object)
        .ok_or_else(invalid)?;
    if !(1..=32).contains(&cases.len())
        || (payload.contains_key("when") && payload.contains_key("payload"))
    {
        return Err(invalid());
    }
    let mut seen = HashSet::new();
    for case in cases {
        let name = case.as_str().ok_or_else(invalid)?;
        if name.is_empty()
            || name.len() > 64
            || !name
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.' | b'-'))
            || !seen.insert(name)
        {
            return Err(invalid());
        }
    }
    if !seen.contains(value) {
        return Err(invalid());
    }
    bounded(config.get("payload").ok_or_else(invalid)?)?;
    Ok(json!({"when": {value: true}, "payload": payload}))
}

/// Execute a rendered JSON compose operation, validating an optional output schema.
pub fn compose(config: &Map<String, Value>) -> Result<Value, AdapterError> {
    if !allowed(config, &["payload", "jsonSchema"]) {
        return Err(invalid());
    }
    let source = config.get("payload").ok_or_else(invalid)?;
    if !source.is_object() {
        return Err(invalid());
    }
    bounded(source)?;
    let payload = source.clone();
    validate_payload(config, &payload)?;
    Ok(payload)
}

fn validate_payload(config: &Map<String, Value>, payload: &Value) -> Result<(), AdapterError> {
    bounded(payload)?;
    if let Some(schema) = config.get("jsonSchema") {
        noko_workflow::validate::validate_output_schema(schema).map_err(|_| invalid())?;
        if validate_output(schema, payload, true, &ValidatorOptions::default())
            .map_err(|_| invalid())?
            != ValidationStatus::Accepted
        {
            return Err(invalid());
        }
    }
    Ok(())
}

fn integer(
    config: &Map<String, Value>,
    key: &str,
    default: usize,
    min: usize,
    max: usize,
) -> Result<usize, AdapterError> {
    match config.get(key) {
        None => Ok(default),
        Some(value) => value
            .as_u64()
            .and_then(|n| usize::try_from(n).ok())
            .filter(|n| (min..=max).contains(n))
            .ok_or_else(invalid),
    }
}

/// Batch rendered items with size, identity and encoded-byte bounds.
/// Bound batches carry a canonical receipt for authenticated fanout joins.
pub fn batch(config: &Map<String, Value>) -> Result<Value, AdapterError> {
    if !allowed(
        config,
        &[
            "items",
            "size",
            "minItems",
            "maxItems",
            "uniqueBy",
            "jsonSchema",
            "context",
            "maxBatchBytes",
            "bindItems",
        ],
    ) {
        return Err(invalid());
    }
    let items = config
        .get("items")
        .and_then(Value::as_array)
        .ok_or_else(invalid)?;
    let size = integer(config, "size", 1, 1, 10_000)?;
    let min = integer(config, "minItems", 0, 0, 10_000)?;
    let max = integer(config, "maxItems", 10_000, 0, 10_000)?;
    let limit = integer(config, "maxBatchBytes", MAX_BYTES, 2, MAX_BYTES)?;
    if min > max || !(min..=max).contains(&items.len()) {
        return Err(invalid());
    }
    let key = match config.get("uniqueBy") {
        None => None,
        Some(Value::String(key)) if !key.is_empty() && key.len() <= 256 => Some(key),
        _ => return Err(invalid()),
    };
    if let Some(key) = key {
        let mut seen = HashSet::new();
        for item in items {
            let id = item
                .get(key)
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .ok_or_else(invalid)?;
            if !seen.insert(id) {
                return Err(invalid());
            }
        }
    }
    let bind = match config.get("bindItems") {
        None => false,
        Some(Value::Bool(value)) => *value,
        _ => return Err(invalid()),
    };
    if bind && key.is_none() {
        return Err(invalid());
    }
    let mut batches: Vec<Vec<&Value>> = Vec::new();
    let mut current = Vec::new();
    let mut bytes = 2;
    for item in items {
        check_depth(item, 0)?;
        let mut budget = Budget(limit);
        budget.charge_value(item)?;
        let item_bytes = limit - budget.0;
        if item_bytes + 2 > limit {
            return Err(invalid());
        }
        if current.len() == size || bytes + item_bytes + usize::from(!current.is_empty()) > limit {
            batches.push(std::mem::take(&mut current));
            bytes = 2;
        }
        bytes += item_bytes + usize::from(!current.is_empty());
        current.push(item);
    }
    if !current.is_empty() {
        batches.push(current);
    }
    // Charge the full output before cloning any item or context into it.
    let mut output_budget = Budget(MAX_BYTES);
    output_budget.charge(b"{\"items\":[],\"itemCount\":,\"batchCount\":}".len())?;
    serde_json::to_writer(&mut output_budget, &items.len()).map_err(|_| invalid())?;
    serde_json::to_writer(&mut output_budget, &batches.len()).map_err(|_| invalid())?;
    for (index, batch) in batches.iter().enumerate() {
        output_budget.charge(usize::from(index != 0) + 2)?;
        for (item_index, item) in batch.iter().enumerate() {
            output_budget.charge(usize::from(item_index != 0))?;
            output_budget.charge_value(item)?;
        }
    }
    if let Some(context) = config.get("context") {
        output_budget.charge(b",\"context\":".len())?;
        check_depth(context, 0)?;
        output_budget.charge_value(context)?;
    }
    let batch_count = batches.len();
    let batches: Vec<Value> = batches
        .into_iter()
        .map(|batch| Value::Array(batch.into_iter().cloned().collect()))
        .collect();
    let sealed = if bind {
        Some(receipt::seal(
            &batches,
            key.ok_or_else(invalid)?,
            config.get("context").unwrap_or(&Value::Null),
        )?)
    } else {
        None
    };
    let mut result = json!({"items":batches, "itemCount":items.len(), "batchCount":batch_count});
    let result_obj = result.as_object_mut().ok_or_else(invalid)?;
    if bind {
        result_obj.insert("receipt".into(), sealed.ok_or_else(invalid)?);
    } else if let Some(context) = config.get("context") {
        result_obj.insert("context".into(), context.clone());
    }
    validate_payload(config, &result)?;
    Ok(result)
}
