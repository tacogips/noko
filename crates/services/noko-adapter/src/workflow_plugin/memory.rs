//! Workflow memory operations bound to a host-owned store and workflow.
use super::BuiltinWorkflow;
use super::composition::OwnerMemoryStore;
use noko_memory::store::{
    MemoryId,
    records::{RecordInput, RecordQuery, RecordQueryLimits},
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::{Map, Value, json};
use std::collections::BTreeSet;

/// Host-supplied memory root, workflow and permitted memory identifiers.
pub struct MemoryBuiltinWorkflow<'a> {
    pub store: OwnerMemoryStore<'a>,
    pub workflow_id: WorkflowId,
    pub allowed_memories: BTreeSet<String>,
    pub query_limits: RecordQueryLimits,
    pub default_node_id: Option<String>,
    pub fallback: &'a dyn BuiltinWorkflow,
}

fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized memory operation".into())
}
fn is_memory(id: &str) -> bool {
    matches!(
        id,
        "noko/memory-save"
            | "noko/memory-update"
            | "noko/memory-load"
            | "noko/memory-search"
            | "noko/durable-queue"
            | "noko/snapshot-store"
            | "noko/snapshot-scan"
            | "noko/snapshot-rotate"
    )
}
fn strings(value: Option<&Value>) -> Result<Vec<String>, AdapterError> {
    match value {
        None => Ok(vec![]),
        Some(Value::Array(items)) if items.len() <= 100 => items
            .iter()
            .map(|v| {
                v.as_str()
                    .filter(|s| !s.is_empty() && s.len() <= 1024)
                    .map(str::to_owned)
                    .ok_or_else(invalid)
            })
            .collect(),
        _ => Err(invalid()),
    }
}
fn ids(value: Option<&Value>) -> Result<Vec<i64>, AdapterError> {
    match value {
        None => Ok(vec![]),
        Some(Value::Array(items)) if items.len() <= 100 => items
            .iter()
            .map(|v| v.as_i64().filter(|n| *n > 0).ok_or_else(invalid))
            .collect(),
        _ => Err(invalid()),
    }
}
fn file_records(
    value: &Value,
    input: &Value,
    kind: Option<&str>,
) -> Result<Vec<Value>, AdapterError> {
    let entries = value
        .as_array()
        .filter(|items| items.len() <= 100)
        .ok_or_else(invalid)?;
    let mut result = Vec::new();
    for entry in entries {
        if entry.is_null() {
            continue;
        }
        let raw_path = if entry.is_string() {
            entry
        } else {
            ["path", "localPath", "imagePath", "downloadPath"]
                .iter()
                .find_map(|key| entry.get(key))
                .ok_or_else(invalid)?
        };
        let rendered = render(raw_path, input, 0, &mut 4096)?;
        let path = rendered
            .as_str()
            .filter(|s| !s.is_empty() && !s.chars().any(char::is_control))
            .ok_or_else(invalid)?;
        if std::path::Path::new(path)
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
        {
            return Err(invalid());
        }
        let select = |names: &[&str]| {
            names
                .iter()
                .find_map(|name| entry.get(name))
                .cloned()
                .unwrap_or(Value::Null)
        };
        let media = select(&["mediaType", "contentType", "mimetype", "mimeType"]);
        let file_kind = entry
            .get("kind")
            .cloned()
            .unwrap_or_else(|| kind.map_or(Value::Null, |s| json!(s)));
        let name = select(&["name", "fileName"]);
        let size = select(&["sizeBytes", "fileSize"]);
        if [&media, &file_kind, &name]
            .iter()
            .any(|v| !v.is_null() && !v.is_string())
            || (!size.is_null() && size.as_i64().is_none_or(|v| v <= 0))
        {
            return Err(invalid());
        }
        result.push(
            json!({"path":path,"mediaType":media,"kind":file_kind,"name":name,"sizeBytes":size}),
        );
    }
    Ok(result)
}
fn truncate(text: String, limit: usize) -> String {
    if text.chars().count() > limit {
        format!("{}...", text.chars().take(limit).collect::<String>())
    } else {
        text
    }
}
fn payload_text(value: &Value, depth: usize) -> String {
    if depth >= 4 {
        return truncate(value.to_string(), 300);
    }
    match value {
        Value::String(text) => text.clone(),
        Value::Array(values) => values
            .iter()
            .take(5)
            .map(|v| payload_text(v, depth + 1))
            .collect::<Vec<_>>()
            .join("; "),
        Value::Object(_) => {
            for path in [
                "/text",
                "/replyText",
                "/message",
                "/input/text",
                "/payload/text",
                "/payload/replyText",
                "/payload/event/input/text",
                "/event/input/text",
            ] {
                if let Some(found) = value.pointer(path) {
                    let text = payload_text(found, depth + 1);
                    if !text.is_empty() {
                        return text;
                    }
                }
            }
            truncate(value.to_string(), 500)
        }
        _ => value.to_string(),
    }
}
fn record_projection(records: &[noko_memory::store::records::MemoryRecord]) -> Value {
    let files: Vec<Value> = records
        .iter()
        .flat_map(|r| r.files.iter().cloned())
        .collect();
    let paths = |kind: &str, prefix: &str| -> Vec<Value> {
        files
            .iter()
            .filter(|f| {
                f.get("kind").and_then(Value::as_str) == Some(kind)
                    || f.get("mediaType")
                        .and_then(Value::as_str)
                        .is_some_and(|s| s.starts_with(prefix))
            })
            .filter_map(|f| f.get("path").cloned())
            .collect()
    };
    let file_paths: Vec<_> = files
        .iter()
        .filter_map(|f| f.get("path").cloned())
        .collect();
    let text = records
        .iter()
        .map(|r| {
            let mut payload = r.payload.clone();
            payload.sort_all_objects();
            let payload = truncate(payload_text(&payload, 0), 500);
            let node = r
                .node_id
                .as_ref()
                .map_or(String::new(), |n| format!(" [{n}]"));
            let files = if r.files.is_empty() {
                String::new()
            } else {
                let rendered = r
                    .files
                    .iter()
                    .take(10)
                    .map(|f| {
                        ["kind", "mediaType", "name", "path"]
                            .iter()
                            .filter_map(|k| f.get(k).and_then(Value::as_str))
                            .collect::<Vec<_>>()
                            .join(" ")
                    })
                    .collect::<Vec<_>>()
                    .join("; ");
                format!(" files: {rendered}")
            };
            format!(
                "#{} {}{} {}{}",
                r.record_id, r.registered_at, node, payload, files
            )
        })
        .collect::<Vec<_>>()
        .join("\n");
    json!({"files":files,"filePaths":file_paths,"imagePaths":paths("image","image/"),"audioPaths":paths("audio","audio/"),"videoPaths":paths("video","video/"),"pdfPaths":paths("pdf","application/pdf"),"memoryAttachmentCountRead":file_paths.len(),"recordsText":text})
}
fn lookup<'a>(input: &'a Value, path: &str) -> Result<&'a Value, AdapterError> {
    let mut parts = path.trim().split('.');
    let first = parts
        .next()
        .filter(|part| !part.is_empty())
        .ok_or_else(invalid)?;
    let mut value = if first == "input" {
        input
    } else {
        input.get(first).ok_or_else(invalid)?
    };
    for part in parts {
        if part.is_empty() {
            return Err(invalid());
        }
        value = value.get(part).ok_or_else(invalid)?;
    }
    Ok(value)
}
fn render(
    value: &Value,
    input: &Value,
    depth: usize,
    budget: &mut usize,
) -> Result<Value, AdapterError> {
    if depth > 32 {
        return Err(invalid());
    }
    match value {
        Value::String(s) if s.contains("{{") || s.contains("}}") => {
            if let Some(path) = s.strip_prefix("{{").and_then(|s| s.strip_suffix("}}"))
                && !path.contains("{{")
                && !path.contains("}}")
            {
                let result = lookup(input, path)?;
                let size = serde_json::to_vec(result).map_err(|_| invalid())?.len();
                *budget = budget.checked_sub(size).ok_or_else(invalid)?;
                return Ok(result.clone());
            }
            let mut rest = s.as_str();
            let mut result = String::new();
            while let Some(start) = rest.find("{{") {
                let literal = &rest[..start];
                if literal.contains("}}") {
                    return Err(invalid());
                }
                let tail = &rest[start + 2..];
                let end = tail.find("}}").ok_or_else(invalid)?;
                let found = lookup(input, &tail[..end])?;
                let replacement = match found {
                    Value::String(s) => s.clone(),
                    Value::Null => String::new(),
                    Value::Bool(_) | Value::Number(_) => found.to_string(),
                    _ => return Err(invalid()),
                };
                *budget = budget
                    .checked_sub(literal.len() + replacement.len())
                    .ok_or_else(invalid)?;
                result.push_str(literal);
                result.push_str(&replacement);
                rest = &tail[end + 2..];
            }
            if rest.contains("}}") {
                return Err(invalid());
            }
            *budget = budget.checked_sub(rest.len()).ok_or_else(invalid)?;
            result.push_str(rest);
            Ok(Value::String(result))
        }
        Value::Array(items) => items
            .iter()
            .map(|v| render(v, input, depth + 1, budget))
            .collect::<Result<Vec<_>, _>>()
            .map(Value::Array),
        Value::Object(items) => items
            .iter()
            .map(|(k, v)| {
                *budget = budget.checked_sub(k.len()).ok_or_else(invalid)?;
                Ok((k.clone(), render(v, input, depth + 1, budget)?))
            })
            .collect::<Result<Map<_, _>, AdapterError>>()
            .map(Value::Object),
        _ => {
            let size = serde_json::to_vec(value).map_err(|_| invalid())?.len();
            *budget = budget.checked_sub(size).ok_or_else(invalid)?;
            Ok(value.clone())
        }
    }
}

impl BuiltinWorkflow for MemoryBuiltinWorkflow<'_> {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if is_memory(id) {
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
        if is_memory(id) {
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
        if !is_memory(id) {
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
            if id == "noko/durable-queue" {
                return super::queue::execute(self, request, authored);
            }
            if id == "noko/snapshot-store" {
                return super::snapshot::execute(self, request, authored);
            }
            if id == "noko/snapshot-scan" {
                return super::snapshot::scan(self, request, authored);
            }
            if id == "noko/snapshot-rotate" {
                return super::snapshot::rotate(self, request, authored);
            }
            let empty = Map::new();
            let config = authored.config.unwrap_or(&empty);
            let input = request.input.as_object().ok_or_else(invalid)?;
            if serde_json::to_vec(&request.input)
                .map_err(|_| invalid())?
                .len()
                > 1_000_000
                || serde_json::to_vec(config).map_err(|_| invalid())?.len() > 1_000_000
                || [config, input]
                    .iter()
                    .any(|v| v.contains_key("memoryRoot") || v.contains_key("owner"))
            {
                return Err(invalid());
            }
            let field = |name: &str| config.get(name).or_else(|| input.get(name));
            let memory_name_rendered = match field("memoryId") {
                Some(value) => render(value, &request.input, 0, &mut 1024)?,
                None => Value::String("chat-memory".into()),
            };
            let memory_name = memory_name_rendered.as_str().ok_or_else(invalid)?;
            if !self.allowed_memories.contains(memory_name) {
                return Err(invalid());
            }
            let memory_id = MemoryId::new(memory_name).map_err(|_| invalid())?;
            let workflow = workflow_id.as_str();
            let operation = id.strip_prefix("noko/memory-").ok_or_else(invalid)?;
            let tags = if operation == "load" {
                vec![]
            } else if field("tags").is_some() {
                strings(field("tags"))?
            } else {
                field("tag")
                    .and_then(Value::as_str)
                    .map(|v| vec![v.to_owned()])
                    .unwrap_or_default()
            };
            let related = if operation == "load" {
                vec![]
            } else if field("relatedRecordIds").is_some() {
                ids(field("relatedRecordIds"))?
            } else {
                match field("relatedRecordId") {
                    Some(value) => vec![value.as_i64().filter(|id| *id > 0).ok_or_else(invalid)?],
                    None => vec![],
                }
            };
            let node_scope = if field("workflowScopeOnly").and_then(Value::as_bool) == Some(true) {
                None
            } else {
                field("nodeScope").and_then(Value::as_str)
            };
            let output = match operation {
                "save" | "update" => {
                    let payload = if let Some(template) = field("payloadTemplate") {
                        render(template, &request.input, 0, &mut 1_000_000)?
                    } else if let Some(payload) = field("payload") {
                        payload.clone()
                    } else {
                        match field("payloadSource")
                            .and_then(Value::as_str)
                            .unwrap_or("input")
                        {
                            "input" | "resolvedInput" | "variables" => request.input.clone(),
                            "event" => input.get("event").cloned().unwrap_or_else(|| json!({})),
                            _ => return Err(invalid()),
                        }
                    };
                    if serde_json::to_vec(&payload).map_err(|_| invalid())?.len() > 1_000_000 {
                        return Err(invalid());
                    }
                    let nested = [
                        input.get("workflowInput"),
                        request.input.pointer("/event/input"),
                        request.input.pointer("/event/input/payload"),
                        input.get("input"),
                    ];
                    let file_field = field("files")
                        .or_else(|| nested.iter().find_map(|v| v.and_then(|v| v.get("files"))))
                        .or_else(|| field("attachments"))
                        .or_else(|| {
                            nested
                                .iter()
                                .find_map(|v| v.and_then(|v| v.get("attachments")))
                        })
                        .or_else(|| field("filePaths"))
                        .map(|v| (v, None))
                        .or_else(|| {
                            field("imagePaths")
                                .or_else(|| {
                                    nested
                                        .iter()
                                        .find_map(|v| v.and_then(|v| v.get("imagePaths")))
                                })
                                .map(|v| (v, Some("image")))
                        });
                    let files = if field("clearFiles").and_then(Value::as_bool) == Some(true) {
                        Some(vec![])
                    } else if let Some((value, kind)) = file_field {
                        let files = file_records(value, &request.input, kind)?;
                        if files.is_empty() && operation == "update" {
                            None
                        } else {
                            Some(files)
                        }
                    } else if let Some(path) = field("filePath").or_else(|| field("imagePath")) {
                        Some(file_records(
                            &Value::Array(vec![path.clone()]),
                            &request.input,
                            if field("filePath").is_some() {
                                None
                            } else {
                                Some("image")
                            },
                        )?)
                    } else {
                        None
                    };
                    let node_id = match field("nodeId").or_else(|| input.get("memoryNodeId")) {
                        Some(value) => Some(
                            render(value, &request.input, 0, &mut 1024)?
                                .as_str()
                                .filter(|s| !s.is_empty())
                                .ok_or_else(invalid)?
                                .to_owned(),
                        ),
                        None => self.default_node_id.clone(),
                    };
                    let record_input = RecordInput {
                        node_id,
                        tags,
                        related_record_ids: related,
                        files,
                        payload,
                    };
                    let record = if operation == "save" {
                        self.store.save_record(&memory_id, workflow, &record_input)
                    } else {
                        let record_id = field("recordId")
                            .and_then(Value::as_i64)
                            .filter(|n| *n > 0)
                            .ok_or_else(invalid)?;
                        self.store.update_record(
                            &memory_id,
                            workflow,
                            node_scope,
                            record_id,
                            &record_input,
                        )
                    }
                    .map_err(|_| invalid())?;
                    json!({"status":"ok","operation":operation,"memoryId":memory_name,"record":record,"saved":operation == "save","updated":operation == "update"})
                }
                "load" | "search" => {
                    let patterns = if operation == "search" {
                        if field("matchPatterns").is_some() {
                            strings(field("matchPatterns"))?
                        } else {
                            field("match")
                                .and_then(Value::as_str)
                                .map(|s| vec![s.to_owned()])
                                .unwrap_or_default()
                        }
                    } else {
                        vec![]
                    };
                    let limit = field("limit")
                        .map_or(Some(30), Value::as_u64)
                        .and_then(|v| usize::try_from(v).ok())
                        .ok_or_else(invalid)?;
                    let max_payload_bytes = field("maxPayloadBytes")
                        .map_or(Some(1_000_000), Value::as_u64)
                        .and_then(|v| usize::try_from(v).ok())
                        .ok_or_else(invalid)?;
                    let query = RecordQuery {
                        workflow_id: workflow,
                        node_id: node_scope,
                        patterns: &patterns,
                        tags: &tags,
                        related_record_ids: &related,
                        limit,
                        max_payload_bytes,
                        limits: self.query_limits,
                    };
                    let records = self
                        .store
                        .query_records(&memory_id, &query)
                        .map_err(|_| invalid())?;
                    let mut output = record_projection(&records);
                    let fields = output.as_object_mut().ok_or_else(invalid)?;
                    fields.extend(json!({"status":"ok","operation":operation,"memoryId":memory_name,"records":records,"matchPatterns":patterns,"tags":tags,"relatedRecordIds":related,"limit":limit,"maxPayloadBytes":max_payload_bytes}).as_object().ok_or_else(invalid)?.clone());
                    output
                }
                _ => return Err(invalid()),
            };
            Ok(NodeOutcome { output })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn records_text_has_sorted_keys() {
        let record = noko_memory::store::records::MemoryRecord {
            record_id: 1,
            memory_id: "m".into(),
            workflow_id: "w".into(),
            node_id: None,
            registered_at: "t".into(),
            tags: Vec::new(),
            related_record_ids: Vec::new(),
            files: Vec::new(),
            payload: json!({"z": 1, "a": {"y": 2, "b": 3}}),
        };
        assert_eq!(
            record_projection(&[record])["recordsText"],
            r#"#1 t {"a":{"b":3,"y":2},"z":1}"#
        );
    }
}
