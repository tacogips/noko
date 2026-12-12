//! Workflow memory commands backed by the memory store.
use super::Command;
use crate::composition::Composition;
use noko_clock::SystemClock;
use noko_memory::store::{
    MemoryId, MemoryStore, RecordVersion, RetirementScope,
    records::{MemoryRecord, RecordInput, RecordQuery, RecordQueryLimits},
};
use serde_json::{Value, json};
use std::{collections::BTreeSet, path::PathBuf};

fn required<'a>(cmd: &'a Command, key: &str) -> Result<&'a str, String> {
    cmd.value(key).ok_or_else(|| format!("--{key} is required"))
}
fn number<T: std::str::FromStr>(cmd: &Command, key: &str, default: T) -> Result<T, String> {
    cmd.value(key).map_or(Ok(default), |v| {
        v.parse().map_err(|_| format!("invalid --{key}"))
    })
}
fn values(cmd: &Command, key: &str) -> Vec<String> {
    cmd.options.get(key).cloned().unwrap_or_default()
}
fn related(cmd: &Command) -> Result<Vec<i64>, String> {
    values(cmd, "related-id")
        .iter()
        .map(|s| s.parse().map_err(|_| "invalid --related-id".into()))
        .collect()
}
fn payload(cmd: &Command) -> Result<Value, String> {
    let text = match (cmd.value("payload-json"), cmd.value("payload-file")) {
        (Some(text), None) => text.to_owned(),
        (None, Some(path)) => std::fs::read_to_string(path).map_err(super::runtime_error)?,
        _ => return Err("specify exactly one of --payload-json or --payload-file".into()),
    };
    serde_json::from_str(&text).map_err(|e| e.to_string())
}
fn emit(value: &impl serde::Serialize) -> Result<(), String> {
    println!(
        "{}",
        serde_json::to_string(value).map_err(super::runtime_error)?
    );
    Ok(())
}
fn emit_json(mut value: Value) -> Result<(), String> {
    value.sort_all_objects();
    emit(&value)
}
fn sort_record(record: &mut MemoryRecord) {
    record.payload.sort_all_objects();
    for file in &mut record.files {
        file.sort_all_objects();
    }
}
fn emit_record(mut record: MemoryRecord) -> Result<(), String> {
    sort_record(&mut record);
    emit(&record)
}
fn emit_version(mut version: RecordVersion) -> Result<(), String> {
    sort_record(&mut version.record);
    emit(&version)
}
pub(super) fn run(cmd: &Command, ctx: &Composition) -> Result<(), String> {
    let id = MemoryId::new(cmd.positional.first().ok_or("memory ID required")?)
        .map_err(|e| e.to_string())?;
    if cmd.positional.len() != 1 {
        return Err("expected one memory ID".into());
    }
    let root = cmd
        .value("memory-root")
        .map_or_else(|| ctx.app_root.join("memory"), PathBuf::from);
    let clock = SystemClock;
    let store = MemoryStore::new(&root, &clock);
    match cmd.operation.as_str() {
        "save" | "update" => {
            for key in ["record-id", "all-workflows"] {
                if cmd.operation == "save" && cmd.value(key).is_some() {
                    return Err(format!("--{key} is not supported for save"));
                }
            }
            if cmd.options.contains_key("all-workflows") {
                return Err("--all-workflows is not supported for update".into());
            }
            if cmd.value("registered-at").is_some() || cmd.value("history-retention").is_some() {
                return Err(
                    "registered-at and history retention are not supported by the memory store"
                        .into(),
                );
            }
            if cmd.options.contains_key("clear-files") && cmd.options.contains_key("file") {
                return Err("--file and --clear-files are mutually exclusive".into());
            }
            let files = if cmd.options.contains_key("clear-files") {
                Some(Vec::new())
            } else if cmd.options.contains_key("file") {
                Some(values(cmd, "file").into_iter().map(Value::String).collect())
            } else {
                None
            };
            let input = RecordInput {
                node_id: cmd.value("node-id").map(str::to_owned),
                tags: values(cmd, "tag"),
                related_record_ids: related(cmd)?,
                files,
                payload: payload(cmd)?,
            };
            let workflow = required(cmd, "workflow-id")?;
            let record = if cmd.operation == "save" {
                store.save_record(&id, workflow, &input)
            } else {
                store.update_record(
                    &id,
                    workflow,
                    None,
                    required(cmd, "record-id")?
                        .parse()
                        .map_err(|_| "invalid --record-id")?,
                    &input,
                )
            }
            .map_err(super::runtime_error)?;
            emit_record(record)
        }
        "metadata" => emit_json(
            json!({"memoryId": id.as_str(), "databasePath": root.join(format!("{}.sqlite", id.as_str()))}),
        ),
        "load" | "search" | "tags" | "related-ids" => {
            if cmd.value("payload-json").is_some() || cmd.value("payload-file").is_some() {
                return Err("payload filters are not supported for queries".into());
            }
            if cmd.options.contains_key("all-workflows") {
                return Err(
                    "all-workflow record queries are not supported by the memory store".into(),
                );
            }
            if cmd.value("offset").is_some() || cmd.value("sort").is_some() {
                return Err("offset and sort are not supported by the memory store".into());
            }
            let workflow = required(cmd, "workflow-id")?;
            let patterns = values(cmd, "match");
            let tags = values(cmd, "tag");
            let related = related(cmd)?;
            let query = RecordQuery {
                workflow_id: workflow,
                node_id: None,
                patterns: &patterns,
                tags: &tags,
                related_record_ids: &related,
                limit: number(cmd, "limit", 30)?,
                max_payload_bytes: number(cmd, "max-payload-bytes", 1_000_000)?,
                limits: RecordQueryLimits::default(),
            };
            let records = if let Some(record_id) = cmd.value("record-id") {
                let record_id = record_id.parse().map_err(|_| "invalid --record-id")?;
                store.query_record_by_id(&id, &query, record_id)
            } else {
                store.query_records(&id, &query)
            }
            .map_err(super::runtime_error)?;
            match cmd.operation.as_str() {
                "tags" => emit_json(json!({"tags": records
                        .into_iter()
                        .flat_map(|r| r.tags)
                        .collect::<BTreeSet<_>>()})),
                "related-ids" => emit_json(json!({"relatedIds": records
                        .into_iter()
                        .flat_map(|r| r.related_record_ids)
                        .collect::<BTreeSet<_>>()})),
                _ => emit_json(json!({"records": records})),
            }
        }
        "retire-history" => {
            let complete_scope = cmd
                .value("memory-root")
                .is_some_and(|path| PathBuf::from(path).is_absolute())
                && [
                    "record-id",
                    "workflow-id",
                    "node-id",
                    "tag",
                    "expected-head-version",
                    "through-version",
                ]
                .iter()
                .all(|key| cmd.value(key).is_some_and(|value| !value.is_empty()));
            if !complete_scope {
                return Err(super::runtime_error(
                    "retire-history requires explicit absolute --memory-root, --record-id, --workflow-id, --node-id, --tag, --expected-head-version and --through-version",
                ));
            }
            let tags = values(cmd, "tag");
            let scope = RetirementScope {
                record_id: required(cmd, "record-id")?
                    .parse()
                    .map_err(|_| "invalid --record-id")?,
                workflow_id: required(cmd, "workflow-id")?,
                node_id: required(cmd, "node-id")?,
                tags: &tags,
                through_version: required(cmd, "through-version")?
                    .parse()
                    .map_err(|_| "invalid --through-version")?,
                expected_head_version: required(cmd, "expected-head-version")?
                    .parse()
                    .map_err(|_| "invalid --expected-head-version")?,
            };
            let count = store
                .retire_scoped(&id, &scope, cmd.options.contains_key("dry-run"))
                .map_err(super::runtime_error)?;
            emit_json(json!({"retired": count}))
        }
        "history" | "show-version" | "restore-version" | "undo" | "redo" => {
            for key in [
                "diff-against",
                "history-retention",
                "workflow-id",
                "node-id",
                "tag",
            ] {
                if cmd.value(key).is_some() {
                    return Err(format!(
                        "--{key} is not supported by this history operation"
                    ));
                }
            }
            if cmd
                .value("output")
                .is_some_and(|v| !matches!(v, "json" | "text"))
            {
                return Err("output must be text or json".into());
            }
            let record_id: i64 = required(cmd, "record-id")?
                .parse()
                .map_err(|_| "invalid --record-id")?;
            match cmd.operation.as_str() {
                "history" => {
                    let limit = number(cmd, "limit", 30_usize)?;
                    let before = cmd
                        .value("before-version")
                        .map(|v| v.parse::<i64>().map_err(|_| "invalid --before-version"))
                        .transpose()?;
                    let versions = store
                        .list_history_before(&id, record_id, limit, before)
                        .map_err(super::runtime_error)?;
                    emit_json(json!({"versions": versions}))
                }
                "show-version" => emit_version(
                    store
                        .show_version(
                            &id,
                            record_id,
                            required(cmd, "version")?
                                .parse()
                                .map_err(|_| "invalid --version")?,
                        )
                        .map_err(super::runtime_error)?,
                ),
                "restore-version" => emit_version(
                    store
                        .restore_version(
                            &id,
                            record_id,
                            required(cmd, "version")?
                                .parse()
                                .map_err(|_| "invalid --version")?,
                            required(cmd, "expected-head-version")?
                                .parse()
                                .map_err(|_| "invalid --expected-head-version")?,
                        )
                        .map_err(super::runtime_error)?,
                ),
                "undo" => emit_version(
                    store
                        .undo(
                            &id,
                            record_id,
                            required(cmd, "expected-head-version")?
                                .parse()
                                .map_err(|_| "invalid --expected-head-version")?,
                        )
                        .map_err(super::runtime_error)?,
                ),
                "redo" => emit_version(
                    store
                        .redo(
                            &id,
                            record_id,
                            required(cmd, "expected-head-version")?
                                .parse()
                                .map_err(|_| "invalid --expected-head-version")?,
                        )
                        .map_err(super::runtime_error)?,
                ),
                _ => unreachable!(),
            }
        }
        _ => Err("unknown memory operation".into()),
    }
}
