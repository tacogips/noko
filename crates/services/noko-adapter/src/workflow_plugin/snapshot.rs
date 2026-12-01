//! Authored snapshot-store dispatch over host-owned memory.
use super::{data::render_config, memory::MemoryBuiltinWorkflow};
use noko_memory::store::{
    MemoryId,
    snapshot::{SnapshotAction, SnapshotHead},
};
use noko_session::{AdapterError, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest};
use serde_json::{Value, json};

fn invalid() -> AdapterError {
    AdapterError("invalid snapshot-store configuration or payload".into())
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
        "noko/snapshot-store",
        authored.config.ok_or_else(invalid)?,
        &request.input,
    )?;
    if config.keys().any(|k| {
        ![
            "action",
            "storage",
            "expectedHead",
            "value",
            "context",
            "maxPayloadBytes",
            "label",
            "expiresInSeconds",
            "retainedLabels",
        ]
        .contains(&k.as_str())
    }) {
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
        None => "checkpoint",
        Some(v) => text(Some(v))?,
    };
    let limit = match config.get("maxPayloadBytes") {
        None => 7_990_000,
        Some(v) => v
            .as_u64()
            .and_then(|n| usize::try_from(n).ok())
            .filter(|n| (1..=64 * 1024 * 1024 - 4096).contains(n))
            .ok_or_else(invalid)?,
    };
    let frame = (limit + 10_000).min(64 * 1024 * 1024);
    let size = |v: &Value| {
        serde_json::to_vec(v)
            .map(|b| b.len())
            .map_err(|_| invalid())
    };
    if size(&Value::Object(config.clone()))? > frame {
        return Err(invalid());
    }
    let action = text(config.get("action"))?;
    let expected: Option<SnapshotHead> = match config.get("expectedHead") {
        None | Some(Value::Null) => None,
        Some(v) => Some(serde_json::from_value(v.clone()).map_err(|_| invalid())?),
    };
    if expected.as_ref().is_some_and(|h| {
        h.record_id <= 0
            || h.version <= 0
            || h.scope.len() != 64
            || !h
                .scope
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    }) {
        return Err(invalid());
    }
    let label = || text(config.get("label"));
    let labels: Option<Vec<String>> = config
        .get("retainedLabels")
        .map(|v| serde_json::from_value(v.clone()).map_err(|_| invalid()))
        .transpose()?;
    let ttl = config
        .get("expiresInSeconds")
        .map(|v| v.as_i64().ok_or_else(invalid))
        .transpose()?;
    let forbidden = |keys: &[&str]| keys.iter().any(|k| config.contains_key(*k));
    let operation = match action {
        "load"
            if !forbidden(&[
                "value",
                "expectedHead",
                "expiresInSeconds",
                "retainedLabels",
                "label",
            ]) =>
        {
            SnapshotAction::Load
        }
        "load-retained"
            if !forbidden(&[
                "value",
                "expectedHead",
                "expiresInSeconds",
                "retainedLabels",
            ]) =>
        {
            SnapshotAction::LoadRetained { label: label()? }
        }
        "commit"
            if config.contains_key("expectedHead")
                && !forbidden(&["label", "expiresInSeconds", "retainedLabels"]) =>
        {
            let value = config.get("value").ok_or_else(invalid)?;
            if size(value)? + size(config.get("context").unwrap_or(&Value::Null))? + 512 > frame {
                return Err(invalid());
            }
            SnapshotAction::Commit {
                expected: expected.as_ref(),
                value,
            }
        }
        "retain" if config.contains_key("expectedHead") && !forbidden(&["value"]) => {
            SnapshotAction::Retain {
                expected: expected.as_ref().ok_or_else(invalid)?,
                label: label()?,
                ttl,
                labels: labels.as_deref(),
            }
        }
        "release"
            if config.contains_key("expectedHead")
                && !forbidden(&["value", "expiresInSeconds", "retainedLabels"]) =>
        {
            SnapshotAction::Release {
                expected: expected.as_ref().ok_or_else(invalid)?,
                label: label()?,
            }
        }
        _ => return Err(invalid()),
    };
    let response_limit = if action == "retain" {
        limit.min(
            frame
                .checked_sub(size(config.get("context").unwrap_or(&Value::Null))? + 512)
                .ok_or_else(invalid)?,
        )
    } else {
        limit
    };
    let result = host
        .store
        .snapshot(&id, workflow, node, tag, response_limit, operation)
        .map_err(|e| {
            if e.to_string().contains("snapshot head changed") {
                AdapterError("snapshot head changed; reload before committing".into())
            } else {
                AdapterError("snapshot storage operation failed".into())
            }
        })?;
    let found = result.snapshot.is_some();
    let mut payload = json!({"found":found,"head":result.snapshot.as_ref().map(|s|&s.head),"value":result.snapshot.map(|s|s.value),"context":config.get("context").cloned().unwrap_or(Value::Null)});
    if let Some(released) = result.released {
        payload["released"] = json!(released);
    }
    if size(&payload)? > frame {
        return Err(invalid());
    }
    Ok(NodeOutcome {
        output: json!({"when":{"always":true,"found":found,"missing":!found},"payload":payload}),
    })
}

/// Scan one authorized snapshot scope, producing all pages in one transaction.
pub(super) fn scan(
    host: &MemoryBuiltinWorkflow<'_>,
    request: &PluginExecutionRequest,
    authored: PluginAuthoredContext<'_>,
) -> Result<NodeOutcome, AdapterError> {
    let config = render_config(
        "noko/snapshot-scan",
        authored.config.ok_or_else(invalid)?,
        &request.input,
    )?;
    if config
        .keys()
        .any(|k| !["storage", "pageSize", "maxPages", "maxPayloadBytes"].contains(&k.as_str()))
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
        None => "checkpoint",
        Some(v) => text(Some(v))?,
    };
    let bounded = |key: &str, default: usize, max: usize| -> Result<usize, AdapterError> {
        match config.get(key) {
            None => Ok(default),
            Some(v) => v
                .as_u64()
                .and_then(|n| usize::try_from(n).ok())
                .filter(|n| (1..=max).contains(n))
                .ok_or_else(invalid),
        }
    };
    let page_size = bounded("pageSize", 25, 100)?;
    let max_pages = bounded("maxPages", 1, 10)?;
    let limit = bounded("maxPayloadBytes", 7_990_000, 64 * 1024 * 1024 - 4096)?;
    let result = host
        .store
        .snapshot_scan(&id, workflow, node, tag, page_size, max_pages, limit)
        .map_err(|_| AdapterError("snapshot storage operation failed".into()))?;
    let payload = serde_json::to_value(result).map_err(|_| invalid())?;
    if serde_json::to_vec(&payload).map_err(|_| invalid())?.len() > limit {
        return Err(invalid());
    }
    Ok(NodeOutcome {
        output: json!({"when":{"always":true},"payload":payload}),
    })
}

/// Rotate retained labels within one authorized snapshot scope.
pub(super) fn rotate(
    host: &MemoryBuiltinWorkflow<'_>,
    request: &PluginExecutionRequest,
    authored: PluginAuthoredContext<'_>,
) -> Result<NodeOutcome, AdapterError> {
    let config = render_config(
        "noko/snapshot-rotate",
        authored.config.ok_or_else(invalid)?,
        &request.input,
    )?;
    if config
        .keys()
        .any(|k| !["storage", "keep"].contains(&k.as_str()))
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
        None => "checkpoint",
        Some(v) => text(Some(v))?,
    };
    let keep = config
        .get("keep")
        .and_then(Value::as_u64)
        .and_then(|n| usize::try_from(n).ok())
        .filter(|n| *n <= 256)
        .ok_or_else(invalid)?;
    let result = host
        .store
        .snapshot_rotate(&id, workflow, node, tag, keep)
        .map_err(|_| AdapterError("snapshot storage operation failed".into()))?;
    Ok(NodeOutcome {
        output: json!({"when":{"always":true},"payload":result}),
    })
}
