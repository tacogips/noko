//! Standalone memory declaration and record helpers.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// A memory declaration supplied by a workflow layer.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct MemoryDeclarationInput {
    pub id: String,
    pub description: Option<String>,
    pub purpose: Option<String>,
    pub data_schema: Option<Value>,
    pub scope: Option<String>,
    pub default_limit: Option<u64>,
    pub history_retention: Option<Value>,
}

/// Merge declarations in priority order, retaining first-seen ordering.
#[must_use]
pub fn effective_node_memories(
    layers: [&[MemoryDeclarationInput]; 4],
) -> Vec<MemoryDeclarationInput> {
    let mut result: Vec<MemoryDeclarationInput> = Vec::new();
    let mut indices: HashMap<&str, usize> = HashMap::new();
    for declaration in layers.into_iter().flatten() {
        if let Some(&index) = indices.get(declaration.id.as_str()) {
            let existing = &mut result[index];
            if existing.description.is_none() {
                existing.description.clone_from(&declaration.description);
            }
            if existing.purpose.is_none() {
                existing.purpose.clone_from(&declaration.purpose);
            }
            if existing.data_schema.is_none() {
                existing.data_schema.clone_from(&declaration.data_schema);
            }
            if existing.scope.is_none() {
                existing.scope.clone_from(&declaration.scope);
            }
            if existing.default_limit.is_none() {
                existing.default_limit = declaration.default_limit;
            }
            if existing.history_retention.is_none() {
                existing
                    .history_retention
                    .clone_from(&declaration.history_retention);
            }
        } else {
            indices.insert(&declaration.id, result.len());
            result.push(declaration.clone());
        }
    }
    result
}

/// Whether a built-in memory plugin should be excluded from automatic recording.
#[must_use]
pub fn is_memory_plugin_excluded(plugin_id: &str) -> bool {
    let name = ["noko/", "vemna/", "riela/"]
        .iter()
        .find_map(|prefix| plugin_id.strip_prefix(prefix))
        .unwrap_or(plugin_id);
    matches!(
        name,
        "chat-persona-memory-read"
            | "chat-persona-memory-write"
            | "memory-save"
            | "memory-update"
            | "memory-load"
            | "memory-search"
    )
}

/// Bound the depth, arrays and strings of an untrusted memory value.
#[must_use]
pub fn sanitize_memory_value(value: &Value) -> Value {
    fn visit(value: &Value, depth: usize) -> Value {
        match value {
            Value::Array(_) | Value::Object(_) if depth >= 6 => Value::Null,
            Value::Array(items) => {
                Value::Array(items.iter().take(20).map(|v| visit(v, depth + 1)).collect())
            }
            Value::Object(items) => Value::Object(
                items
                    .iter()
                    .map(|(k, v)| (k.clone(), visit(v, depth + 1)))
                    .collect(),
            ),
            Value::String(s) => Value::String(s.chars().take(2_000).collect()),
            other => other.clone(),
        }
    }
    visit(value, 0)
}

/// Linkage for records created around a node execution.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct MemoryRecordContext {
    pub workflow_id: String,
    pub session_id: String,
    pub step_id: String,
    pub node_id: String,
    pub execution_index: u64,
}

/// A successful or failed node outcome to record.
#[derive(Clone, Debug, PartialEq)]
// gpui enables serde_json/preserve_order under workspace feature unification,
// which enlarges `Value`; the variant sizes are not a hot-path concern.
#[allow(clippy::large_enum_variant)]
pub enum MemoryOutboxOutcome {
    Succeeded {
        output: Value,
        execution_id: String,
        status: String,
        published_messages: Value,
        when: Value,
        is_root_output: bool,
    },
    Failed {
        failure_reason: String,
    },
}

fn base_record(context: &MemoryRecordContext, direction: &str) -> Value {
    json!({"source": "riela-node-manager", "direction": direction,
        "workflowId": context.workflow_id, "sessionId": context.session_id,
        "stepId": context.step_id, "nodeId": context.node_id,
        "executionIndex": context.execution_index})
}

/// Build an inbox record without performing I/O.
#[must_use]
pub fn build_inbox_record(context: &MemoryRecordContext, input: &Value) -> Value {
    let mut record = base_record(context, "inbox");
    record["input"] = sanitize_memory_value(input);
    record
}

/// Build an outbox record without performing I/O.
#[must_use]
pub fn build_outbox_record(context: &MemoryRecordContext, outcome: &MemoryOutboxOutcome) -> Value {
    let mut record = base_record(context, "outbox");
    match outcome {
        MemoryOutboxOutcome::Succeeded {
            output,
            execution_id,
            status,
            published_messages,
            when,
            is_root_output,
        } => {
            record["output"] = sanitize_memory_value(output);
            record["executionId"] = json!(execution_id);
            record["status"] = json!(status);
            record["publishedMessages"] = sanitize_memory_value(published_messages);
            record["when"] = sanitize_memory_value(when);
            record["isRootOutput"] = json!(is_root_output);
        }
        MemoryOutboxOutcome::Failed { failure_reason } => {
            record["output"] = Value::Null;
            record["status"] = json!("failed");
            record["failureReason"] = sanitize_memory_value(&json!(failure_reason));
        }
    }
    record
}

/// Record an inbox for each effective declaration, unless recording is excluded.
pub fn record_memory_inbox(
    store: &crate::store::MemoryStore<'_>,
    memories: &[MemoryDeclarationInput],
    plugin_id: Option<&str>,
    context: &MemoryRecordContext,
    input: &Value,
) -> Result<(), crate::store::MemoryError> {
    record_for_memories(
        store,
        memories,
        plugin_id,
        context,
        build_inbox_record(context, input),
    )
}

/// Record a success or failure outbox for each effective declaration.
pub fn record_memory_outbox(
    store: &crate::store::MemoryStore<'_>,
    memories: &[MemoryDeclarationInput],
    plugin_id: Option<&str>,
    context: &MemoryRecordContext,
    outcome: &MemoryOutboxOutcome,
) -> Result<(), crate::store::MemoryError> {
    record_for_memories(
        store,
        memories,
        plugin_id,
        context,
        build_outbox_record(context, outcome),
    )
}

fn record_for_memories(
    store: &crate::store::MemoryStore<'_>,
    memories: &[MemoryDeclarationInput],
    plugin_id: Option<&str>,
    context: &MemoryRecordContext,
    data: Value,
) -> Result<(), crate::store::MemoryError> {
    if memories.is_empty() || plugin_id.is_some_and(is_memory_plugin_excluded) {
        return Ok(());
    }
    // Validate all identifiers and serialize metadata before any write.
    let declarations = memories
        .iter()
        .map(|memory| {
            Ok((
                crate::store::MemoryId::new(memory.id.clone())?,
                serde_json::to_value(memory)?,
            ))
        })
        .collect::<Result<Vec<_>, crate::store::MemoryError>>()?;
    for (id, metadata) in declarations {
        store.register_metadata(&id, &metadata)?;
        store.save(
            &id,
            &crate::store::MemoryEntry {
                workflow_id: context.workflow_id.clone(),
                data: data.clone(),
            },
        )?;
    }
    Ok(())
}
