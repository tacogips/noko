//! `noko-x-reader digest [--json] [--pretty]` reads one bounded JSON object.
//! `operation` selects a local digest stage. Prior results are supplied as
//! `upstream[].output.payload`. State operations use runtime-provided roots.

use std::{ffi::OsStr, io::Read, path::PathBuf};

use noko_clock::{Clock, InstantUtc, SystemClock};
use noko_plugin_x_cli::{Outcome, error};
use noko_plugin_x_core::{env::EnvMap, error::XErrorCode};
use noko_plugin_x_read::digest::{
    no_digest_from_upstream, normalize_from_upstream,
    state::{DigestStateContext, persist_state_checked, read_state},
    validate_summary_output,
};
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;

use crate::read_runtime::read_json;

const MAX_BYTES: usize = 8_000_000;
const STATE_FIELDS: &[&str] = &[
    "stateBackend",
    "stateFile",
    "stateStoreId",
    "stateScope",
    "stateKey",
    "kvRoot",
];
const STATE_FILE_ENV: &[&str] = &["NOKO_X_DIGEST_STATE_FILE", "RIELA_X_DIGEST_STATE_FILE"];
const READ_ENV: &[&str] = &[
    "NOKO_X_DIGEST_ACCOUNT_USERNAME",
    "RIELA_X_DIGEST_ACCOUNT_USERNAME",
    "X_GW_ACCOUNT_USERNAME",
    "NOKO_X_DIGEST_LOOKBACK_MINUTES",
    "RIELA_X_DIGEST_LOOKBACK_MINUTES",
    "NOKO_X_DIGEST_MAX_POSTS",
    "RIELA_X_DIGEST_MAX_POSTS",
];

#[derive(Clone, Copy)]
enum Operation {
    ReadState,
    Normalize,
    ValidateSummary,
    PersistState,
    NoOutput,
}

impl Operation {
    fn parse(value: Option<&Value>) -> Result<Self, XErrorCode> {
        match value.and_then(Value::as_str).map(str::trim) {
            Some("read-state") => Ok(Self::ReadState),
            Some("normalize-fetched-posts") => Ok(Self::Normalize),
            Some("validate-summary-output") => Ok(Self::ValidateSummary),
            Some("persist-state") => Ok(Self::PersistState),
            Some("no-digest-output") => Ok(Self::NoOutput),
            Some(operation) if !operation.is_empty() => Err(XErrorCode::Unsupported),
            _ => Err(XErrorCode::ValidationError),
        }
    }

    fn uses_state(self) -> bool {
        matches!(self, Self::ReadState | Self::PersistState)
    }
}

pub(super) fn run(input: impl Read) -> Outcome {
    let result = read_json(input, MAX_BYTES).and_then(|config| execute(&config));
    match result {
        Ok(output) => Outcome {
            code: 0,
            output: json!({"ok":true,"data":output}),
        },
        Err(category) => error(category),
    }
}

fn execute(config: &Value) -> Result<Value, XErrorCode> {
    let invalid = XErrorCode::ValidationError;
    let fields = config.as_object().ok_or(invalid)?;
    let operation = Operation::parse(fields.get("operation"))?;
    validate_fields(fields, operation)?;
    let now = match fields.get("nowIso") {
        Some(value) => value
            .as_str()
            .filter(|value| value.len() <= 64)
            .and_then(|value| value.parse::<InstantUtc>().ok())
            .ok_or(invalid)?,
        None => SystemClock.now(),
    };
    let step_id = identifier(fields.get("stepId"))?;
    let result = match operation {
        Operation::ReadState | Operation::PersistState => {
            execute_state(operation, config, now, step_id)?
        }
        Operation::Normalize => normalize_from_upstream(config, now).map_err(|err| err.code)?,
        Operation::ValidateSummary => validate_summary_output(config).map_err(|err| err.code)?,
        Operation::NoOutput => no_digest_from_upstream(config),
    };
    checked_result(result, step_id)
}

fn checked_result(mut result: Value, step_id: Option<&str>) -> Result<Value, XErrorCode> {
    let payload = result.as_object_mut().ok_or(XErrorCode::InternalError)?;
    payload.entry("status").or_insert_with(|| json!("ok"));
    payload.insert("addon".to_owned(), json!("noko/x-digest"));
    if let Some(step) = step_id {
        payload.insert("stepId".to_owned(), json!(step));
    }
    if !serde_json::to_vec(&result).is_ok_and(|encoded| encoded.len() <= MAX_BYTES) {
        return Err(XErrorCode::ValidationError);
    }
    Ok(result)
}

fn validate_fields(config: &Map<String, Value>, operation: Operation) -> Result<(), XErrorCode> {
    let invalid = XErrorCode::ValidationError;
    for (field, value) in config {
        match field.as_str() {
            "operation" | "version" | "nowIso" | "stepId" | "upstream" | "workflowId" => {}
            "workflowInput" if operation.uses_state() => {}
            field
                if operation.uses_state()
                    && STATE_FIELDS.contains(&field)
                    && valid_setting(value) => {}
            _ => return Err(invalid),
        }
    }
    if config.get("version").is_some_and(|version| version != "1")
        || config
            .get("upstream")
            .is_some_and(|input| !input.is_array())
    {
        return Err(invalid);
    }
    let _ = identifier(config.get("workflowId"))?;
    if let Some(input) = config.get("workflowInput") {
        let input = input.as_object().ok_or(invalid)?;
        for (field, value) in input {
            if (field != "accountUsername" && !STATE_FIELDS.contains(&field.as_str()))
                || !valid_setting(value)
            {
                return Err(invalid);
            }
        }
    }
    Ok(())
}

fn valid_setting(value: &Value) -> bool {
    value
        .as_str()
        .is_some_and(|value| !value.chars().any(char::is_control))
}

fn identifier(value: Option<&Value>) -> Result<Option<&str>, XErrorCode> {
    value
        .map(|value| {
            value
                .as_str()
                .filter(|value| {
                    !value.trim().is_empty()
                        && value.len() <= 256
                        && !value.chars().any(char::is_control)
                })
                .ok_or(XErrorCode::ValidationError)
        })
        .transpose()
}

fn execute_state(
    operation: Operation,
    config: &Value,
    now: InstantUtc,
    step_id: Option<&str>,
) -> Result<Value, XErrorCode> {
    let invalid = XErrorCode::ValidationError;
    if std::env::var_os("NOKO_PLUGIN_ID").as_deref() != Some(OsStr::new("x")) {
        return Err(invalid);
    }
    let state_root = absolute_env_path("NOKO_PLUGIN_STATE_DIR")?;
    let workflow_root = absolute_env_path("NOKO_WORKFLOW_WORKING_DIR")?;
    let artifact_root = absolute_env_path("NOKO_ARTIFACT_DIR")?;
    let workflow_input = config.get("workflowInput").unwrap_or(&Value::Null);
    let env = digest_env(operation)?;
    let context = DigestStateContext {
        state_root: state_root.as_deref(),
        working_directory: workflow_root.as_deref(),
        artifact_directory: artifact_root.as_deref(),
        config,
        workflow_input,
        workflow_id: config["workflowId"].as_str(),
        env: &env,
    };
    let cancel = CancellationToken::new();
    match operation {
        Operation::ReadState => read_state(&context, now, &cancel),
        Operation::PersistState => {
            persist_state_checked(&context, config, now, &cancel, |candidate| {
                checked_result(candidate.clone(), step_id).is_ok()
            })
        }
        _ => return Err(XErrorCode::InternalError),
    }
    .map_err(|error| error.code)
}

fn digest_env(operation: Operation) -> Result<EnvMap, XErrorCode> {
    let read = if matches!(operation, Operation::ReadState) {
        READ_ENV
    } else {
        &[]
    };
    STATE_FILE_ENV
        .iter()
        .chain(read)
        .filter_map(|name| match std::env::var(name) {
            Ok(value) => Some(Ok(((*name).to_owned(), value))),
            Err(std::env::VarError::NotPresent) => None,
            Err(std::env::VarError::NotUnicode(_)) => Some(Err(XErrorCode::ValidationError)),
        })
        .collect()
}

fn absolute_env_path(name: &str) -> Result<Option<PathBuf>, XErrorCode> {
    std::env::var_os(name)
        .map(|path| {
            let path = PathBuf::from(path);
            if path.is_absolute() {
                Ok(path)
            } else {
                Err(XErrorCode::ValidationError)
            }
        })
        .transpose()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn digest_input_is_one_object_within_the_workflow_byte_bound() {
        let mut input = br#"{"operation":"no-digest-output"}"#.to_vec();
        input.resize(MAX_BYTES, b' ');
        assert_eq!(run(input.as_slice()).code, 0);
        input.push(b' ');
        assert_eq!(run(input.as_slice()).code, 2);
        assert_eq!(run(&b"{} {}"[..]).code, 2);
    }
}
