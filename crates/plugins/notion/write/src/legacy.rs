//! Validation and failure disposition for legacy workflow actions.
use std::path::PathBuf;

use noko_httpx::Outcome;
use serde_json::{Map, Value, json};

/// A rejected legacy workflow input.
#[derive(Debug, thiserror::Error)]
#[error("policy_blocked: {0}")]
pub struct PolicyError(pub String);

/// Validated legacy workflow operation.
#[derive(Debug)]
pub enum LegacyOperation {
    /// Upload a confined local file.
    Upload {
        path: PathBuf,
        arguments: Map<String, Value>,
        roots: Vec<PathBuf>,
    },
    /// Publish native Notion blocks.
    Publish {
        arguments: Map<String, Value>,
        roots: Vec<PathBuf>,
        allow_attachments: bool,
    },
}

fn nonempty_string<'a>(object: &'a Map<String, Value>, name: &str) -> Option<&'a str> {
    object
        .get(name)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
}

fn reject_unknown(object: &Map<String, Value>, allowed: &[&str]) -> Result<(), PolicyError> {
    let mut unknown: Vec<_> = object
        .keys()
        .filter(|key| !allowed.contains(&key.as_str()))
        .cloned()
        .collect();
    unknown.sort();
    if unknown.is_empty() {
        Ok(())
    } else {
        Err(PolicyError(format!(
            "unknown arguments: {}",
            unknown.join(", ")
        )))
    }
}

fn local_roots(config: &Map<String, Value>) -> Result<Vec<PathBuf>, PolicyError> {
    let Some(value) = config.get("localFileRoots") else {
        return Ok(Vec::new());
    };
    let array = value
        .as_array()
        .ok_or_else(|| PolicyError("localFileRoots must be an array".into()))?;
    array
        .iter()
        .map(|item| {
            item.as_str()
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
                .ok_or_else(|| {
                    PolicyError("localFileRoots entries must be nonempty strings".into())
                })
        })
        .collect()
}

/// Detect and validate a legacy action before generic GraphQL dispatch.
/// Returns `None` for non-legacy operations.
pub fn parse_legacy(
    config: &Map<String, Value>,
    arguments: &Map<String, Value>,
) -> Result<Option<LegacyOperation>, PolicyError> {
    let Some(op) = config.get("operation").and_then(Value::as_str) else {
        return Ok(None);
    };
    if !matches!(op, "uploadLocalFile" | "publishPage") {
        return Ok(None);
    }
    for name in [
        "queryTemplate",
        "variablesTemplate",
        "selection",
        "select",
        "command",
        "argsTemplate",
    ] {
        if config.contains_key(name) {
            return Err(PolicyError(format!(
                "{name} cannot be combined with legacy operations"
            )));
        }
    }
    let roots = local_roots(config)?;
    if op == "uploadLocalFile" {
        reject_unknown(
            arguments,
            &["path", "filename", "contentType", "kind", "caption"],
        )?;
        for (key, value) in arguments {
            if !value.is_string() {
                return Err(PolicyError(format!("{key} must be a string")));
            }
        }
        let path = nonempty_string(arguments, "path")
            .ok_or_else(|| PolicyError("path is required".into()))?;
        if let Some(kind) = arguments.get("kind").and_then(Value::as_str)
            && !matches!(kind, "image" | "file")
        {
            return Err(PolicyError("invalid upload kind".into()));
        }
        if arguments.get("kind").and_then(Value::as_str) == Some("image")
            && arguments
                .get("contentType")
                .and_then(Value::as_str)
                .is_some_and(|v| !v.starts_with("image/"))
        {
            return Err(PolicyError(
                "image upload requires image content type".into(),
            ));
        }
        Ok(Some(LegacyOperation::Upload {
            path: path.into(),
            arguments: arguments.clone(),
            roots,
        }))
    } else {
        reject_unknown(
            arguments,
            &[
                "parentId", "pageId", "path", "title", "children", "position",
            ],
        )?;
        if arguments
            .get("children")
            .and_then(Value::as_array)
            .is_none()
        {
            return Err(PolicyError("children must be an array".into()));
        }
        if nonempty_string(arguments, "pageId").is_none() {
            if nonempty_string(arguments, "parentId").is_none()
                || nonempty_string(arguments, "title").is_none()
            {
                return Err(PolicyError(
                    "pageId or parentId and title are required".into(),
                ));
            }
            if let Some(path) = arguments.get("path")
                && !path
                    .as_array()
                    .is_some_and(|v| v.iter().all(|x| x.as_str().is_some_and(|s| !s.is_empty())))
            {
                return Err(PolicyError(
                    "path must be an array of nonempty titles".into(),
                ));
            }
        }
        let allow_attachments = match config.get("allowLocalFileAttachments") {
            None => false,
            Some(Value::Bool(value)) => *value,
            Some(_) => {
                return Err(PolicyError(
                    "allowLocalFileAttachments must be a boolean".into(),
                ));
            }
        };
        Ok(Some(LegacyOperation::Publish {
            arguments: arguments.clone(),
            roots,
            allow_attachments,
        }))
    }
}

/// A failure after attempting a publish action.
#[derive(Debug)]
pub struct PublishFailure {
    pub message: String,
    pub is_retryable: bool,
    pub retry_after: Option<u64>,
    pub effect_outcome: Outcome,
}

/// Preserve the page identifier and prevent replay after any successful mutation.
#[must_use]
pub fn publish_failure(
    page_id: &str,
    details: &Map<String, Value>,
    error: &str,
    non_idempotent_succeeded: bool,
    retryable: bool,
    retry_after: Option<u64>,
    outcome: Outcome,
) -> PublishFailure {
    let mut data = details.clone();
    data.insert("pageId".into(), json!(page_id));
    data.insert("incomplete".into(), json!(true));
    data.insert("error".into(), json!(error));
    PublishFailure {
        message: format!("publishPage incomplete: {}", Value::Object(data)),
        is_retryable: !non_idempotent_succeeded && retryable,
        retry_after: if non_idempotent_succeeded {
            None
        } else {
            retry_after
        },
        effect_outcome: if non_idempotent_succeeded {
            Outcome::Unknown
        } else {
            outcome
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn object(value: Value) -> Map<String, Value> {
        value.as_object().unwrap().clone()
    }
    #[test]
    fn rejects_mixed_and_sorted_unknown_arguments() {
        let mut config = object(json!({"operation":"publishPage", "selection":"x"}));
        assert!(parse_legacy(&config, &Map::new()).is_err());
        config.remove("selection");
        let error = parse_legacy(&config, &object(json!({"z":1,"a":2}))).unwrap_err();
        assert!(error.to_string().contains("a, z"));
    }
    #[test]
    fn partial_write_never_retries_and_retains_page_id() {
        let failure = publish_failure(
            "p1",
            &Map::new(),
            "failed",
            true,
            true,
            Some(3),
            Outcome::Rejected,
        );
        assert!(!failure.is_retryable);
        assert_eq!(failure.retry_after, None);
        assert_eq!(failure.effect_outcome, Outcome::Unknown);
        assert!(failure.message.contains("\"pageId\":\"p1\""));
    }
    #[test]
    fn rejects_invalid_publish_and_accepts_default_disabled() {
        let config = object(json!({"operation":"publishPage"}));
        assert!(
            parse_legacy(
                &config,
                &object(json!({"parentId":"p","title":"t","markdown":"x","children":[]}))
            )
            .is_err()
        );
        let operation =
            parse_legacy(&config, &object(json!({"pageId":"p","children":[]}))).unwrap();
        assert!(matches!(
            operation,
            Some(LegacyOperation::Publish {
                allow_attachments: false,
                ..
            })
        ));
    }
}
