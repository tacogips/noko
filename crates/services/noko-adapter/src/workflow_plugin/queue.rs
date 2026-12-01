//! Authored durable queue dispatch over host-owned scoped memory.
use super::{data::render_config, memory::MemoryBuiltinWorkflow};
use noko_memory::store::MemoryId;
use noko_session::{AdapterError, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest};
use serde_json::{Value, json};

fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized durable queue operation".into())
}
fn text(v: Option<&Value>) -> Result<&str, AdapterError> {
    v.and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(invalid)
}
pub(super) fn execute(
    host: &MemoryBuiltinWorkflow<'_>,
    request: &PluginExecutionRequest,
    authored: PluginAuthoredContext<'_>,
) -> Result<NodeOutcome, AdapterError> {
    let config = render_config(
        "noko/durable-queue",
        authored.config.ok_or_else(invalid)?,
        &request.input,
    )?;
    if config
        .keys()
        .any(|k| !["action", "storage", "requestId", "value"].contains(&k.as_str()))
    {
        return Err(invalid());
    }
    let storage = config
        .get("storage")
        .and_then(Value::as_object)
        .ok_or_else(invalid)?;
    if storage
        .keys()
        .any(|k| !["memoryId", "workflowId", "nodeId", "tag"].contains(&k.as_str()))
    {
        return Err(invalid());
    }
    let name = text(storage.get("memoryId"))?;
    if !host.allowed_memories.contains(name) {
        return Err(invalid());
    }
    let id = MemoryId::new(name).map_err(|_| invalid())?;
    let workflow = host.workflow_id.as_str();
    if storage
        .get("workflowId")
        .is_some_and(|v| v.as_str() != Some(workflow))
    {
        return Err(invalid());
    }
    let node = match storage.get("nodeId") {
        None => host.default_node_id.as_deref(),
        Some(Value::Null) => None,
        Some(v) => Some(text(Some(v))?),
    };
    let tag = match storage.get("tag") {
        None => "queue",
        Some(v) => text(Some(v))?,
    };
    let action = text(config.get("action"))?;
    let request_id = text(config.get("requestId"))?;
    let payload = host
        .store
        .durable_queue(
            &id,
            workflow,
            node,
            tag,
            action,
            request_id,
            config.get("value"),
        )
        .map_err(|_| invalid())?;
    Ok(NodeOutcome {
        output: json!({"when":{"always":true},"payload":payload}),
    })
}
