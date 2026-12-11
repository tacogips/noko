use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_httpx::{DispatchFailure, Stage, WriteRetryDecision};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[AdapterEntry {
    module: "Common.WriteRetry",
    function: "decide",
    kind: AdapterKind::Relational {
        call: decide,
        relation: response_stage_is_status,
        why: "The Lean response stage corresponds to a Rust failure with a status; beforeSend and sending have no status",
    },
}];

fn boolean(args: &Value, key: &str) -> Result<bool, AdapterError> {
    args.get(key)
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode(key.into()))
}

fn decide(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["stage", "bytesWritten", "safeMethod"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let stage = args
        .get("stage")
        .ok_or_else(|| AdapterError::Decode("stage".into()))?;
    crate::canon::exact_keys(stage, &["kind", "fields"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let fields = stage
        .get("fields")
        .ok_or_else(|| AdapterError::Decode("fields".into()))?;
    crate::canon::exact_keys(fields, &[])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let (stage, status) = match stage.get("kind").and_then(Value::as_str) {
        Some("beforeSend") => (Stage::None, None),
        Some("sending") => (Stage::RequestWriting, None),
        Some("response") => (Stage::Response, Some(200)),
        _ => return Err(AdapterError::Decode("stage kind".into())),
    };
    let failure = DispatchFailure {
        stage,
        last_stage: stage,
        bytes_written: boolean(args, "bytesWritten")?,
        reused_conn: false,
        status,
    };
    let kind = match failure.write_retry_decision(boolean(args, "safeMethod")?) {
        WriteRetryDecision::Retry => "retry",
        WriteRetryDecision::Stop => "stop",
        WriteRetryDecision::Unknown => "unknown",
    };
    Ok(json!({"kind": kind, "fields": {}}))
}

fn response_stage_is_status(args: &Value, actual: &Value, expected: &Value) -> bool {
    decide(args).is_ok() && actual == expected
}
