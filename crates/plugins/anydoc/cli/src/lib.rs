#![forbid(unsafe_code)]

mod runtime;
pub use runtime::{Context, Outcome, run};

use noko_plugin_anydoc_core::{ErrorKind, Limits};
use serde_json::Value;

#[derive(Debug, PartialEq, Eq)]
pub struct WorkflowRequest {
    pub paths: Vec<String>,
    pub limits: Limits,
    pub continue_on_error: bool,
}

/// Validates workflow-controlled fields before opening files or launching a converter.
pub fn parse_workflow_request(
    request: &Value,
    cli_override: bool,
) -> Result<WorkflowRequest, ErrorKind> {
    if cli_override
        || request
            .get("version")
            .is_some_and(|v| !v.is_null() && v.as_str() != Some("1"))
    {
        return Err(ErrorKind::PolicyBlocked);
    }
    let addon = request.get("addon").unwrap_or(request);
    let env = addon.get("env");
    if env.is_some_and(|v| !v.is_null() && !v.as_object().is_some_and(|o| o.is_empty())) {
        return Err(ErrorKind::PolicyBlocked);
    }
    let forbidden = [
        "binaryPath",
        "anydocBin",
        "anydoc-bin",
        "converter",
        "converterPath",
        "NOKO_ANYDOC_BIN",
    ];
    for scope in [request, addon] {
        for field in ["config", "inputs", "variables"] {
            if scope
                .get(field)
                .and_then(Value::as_object)
                .is_some_and(|object| forbidden.iter().any(|key| object.contains_key(*key)))
            {
                return Err(ErrorKind::PolicyBlocked);
            }
        }
    }
    let config = addon.get("config").or_else(|| request.get("config"));
    let inputs = addon
        .get("inputs")
        .or_else(|| request.get("inputs"))
        .ok_or(ErrorKind::InvalidArgument)?;
    let number = |key: &str, default: usize| -> Result<usize, ErrorKind> {
        match config.and_then(|v| v.get(key)) {
            None | Some(Value::Null) => Ok(default),
            Some(v) => v
                .as_u64()
                .and_then(|n| usize::try_from(n).ok())
                .ok_or(ErrorKind::InvalidArgument),
        }
    };
    let defaults = Limits::default();
    let limits = Limits {
        max_input_bytes: number("maxInputBytes", defaults.max_input_bytes)?,
        max_markdown_bytes: number("maxMarkdownBytes", defaults.max_markdown_bytes)?,
        max_documents: number("maxDocuments", defaults.max_documents)?,
    }
    .validate()?;
    let mut paths = Vec::new();
    let mut add = |value: &Value| -> Result<(), ErrorKind> {
        if value.is_null() {
            return Ok(());
        }
        let path = value.as_str().ok_or(ErrorKind::InvalidArgument)?;
        if !path.is_empty() && !paths.iter().any(|p| p == path) {
            paths.push(path.to_owned());
        }
        Ok(())
    };
    if let Some(value) = inputs.get("path") {
        add(value)?;
    }
    if let Some(value) = inputs.get("paths")
        && !value.is_null()
    {
        for path in value.as_array().ok_or(ErrorKind::InvalidArgument)? {
            add(path)?;
        }
    }
    if paths.is_empty() {
        return Err(ErrorKind::InvalidArgument);
    }
    if paths.len() > limits.max_documents {
        return Err(ErrorKind::ResourceLimit);
    }
    let continue_on_error = match config.and_then(|v| v.get("continueOnError")) {
        None | Some(Value::Null) => false,
        Some(value) => value.as_bool().ok_or(ErrorKind::InvalidArgument)?,
    };
    Ok(WorkflowRequest {
        paths,
        limits,
        continue_on_error,
    })
}

/// Builds the documented workflow result from independently converted documents.
pub fn workflow_envelope(
    addon: Value,
    step_id: Value,
    documents: Vec<Value>,
    operator_exec: bool,
) -> Value {
    let converted = documents
        .iter()
        .filter(|d| d.get("status").and_then(Value::as_str) == Some("ok"))
        .count();
    let failed = documents.len() - converted;
    let markdown = documents
        .iter()
        .filter_map(|d| {
            if d.get("status").and_then(Value::as_str) == Some("ok") {
                d.get("markdown").and_then(Value::as_str)
            } else {
                None
            }
        })
        .collect::<Vec<_>>()
        .join("\n\n---\n\n");
    let total = documents.len();
    serde_json::json!({
        "status": "ok", "addon": addon, "stepId": step_id,
        "markdown": markdown, "documentCount": total, "convertedCount": converted, "failedCount": failed,
        "replyText": markdown,
        "fileMarkdown": {"documents": documents, "documentCount": total, "convertedCount": converted, "failedCount": failed, "markdown": markdown,
            "converter": {"mode": if operator_exec {"operator-exec"} else {"in-process"}, "library": "noko-anydoc", "version": env!("CARGO_PKG_VERSION")}},
        "when": {"always": true, "has_markdown": !markdown.is_empty(), "has_failures": failed > 0}
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn workflow_authority_rejects_overrides() {
        let base = json!({"addon": {"inputs": {"path": "document.pdf"}}});
        assert_eq!(
            parse_workflow_request(
                &json!({"config":{"binaryPath":"/bad"},"addon":{"config":{},"inputs":{"path":"x"}}}),
                false
            ),
            Err(ErrorKind::PolicyBlocked)
        );
        assert_eq!(
            parse_workflow_request(&base, true),
            Err(ErrorKind::PolicyBlocked)
        );
        for value in [
            json!({"env": {"NOKO_ANYDOC_BIN": "/bad"}, "inputs": {"path": "x"}}),
            json!({"config": {"binaryPath": "/bad"}, "inputs": {"path": "x"}}),
            json!({"inputs": {"path": "x", "anydocBin": "/bad"}}),
        ] {
            assert_eq!(
                parse_workflow_request(&json!({"addon": value}), false),
                Err(ErrorKind::PolicyBlocked)
            );
        }
    }

    #[test]
    fn mixed_results_have_nested_counts_and_signals() {
        let result = workflow_envelope(
            json!("addon"),
            json!("step"),
            vec![
                json!({"status":"ok", "markdown":"hello"}),
                json!({"status":"failed"}),
            ],
            false,
        );
        assert_eq!(result["fileMarkdown"]["documentCount"], 2);
        assert_eq!(result["fileMarkdown"]["convertedCount"], 1);
        assert_eq!(result["fileMarkdown"]["failedCount"], 1);
        assert_eq!(
            result["when"],
            json!({"always":true,"has_markdown":true,"has_failures":true})
        );
    }

    #[test]
    fn paths_are_deduplicated_and_limited() {
        let value = json!({"addon": {"inputs": {"path": "a", "paths": ["a", "b", ""]}}});
        assert_eq!(
            parse_workflow_request(&value, false).map(|r| r.paths),
            Ok(vec!["a".to_owned(), "b".to_owned()])
        );
        assert_eq!(
            parse_workflow_request(&json!({"version": "2"}), false),
            Err(ErrorKind::PolicyBlocked)
        );
    }
}
