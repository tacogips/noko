use crate::Role;
use noko_plugin_pdf_core::{ErrorKind, Limits, PdfError};
use serde_json::{Value, json};
fn denied() -> PdfError {
    PdfError::new(ErrorKind::PolicyDenied, "workflow policy denied")
}
fn forbidden(v: &Value) -> bool {
    match v {
        Value::Object(map) => map.iter().any(|(k, v)| {
            matches!(
                k.as_str(),
                "binaryPath" | "workerPath" | "worker" | "NOKO_PLUGIN_ID" | "pdfBin"
            ) || forbidden(v)
        }),
        Value::Array(values) => values.iter().any(forbidden),
        _ => false,
    }
}
pub fn parse_workflow_request(
    value: &Value,
    role: Role,
) -> Result<(String, Value, Limits), PdfError> {
    if value
        .get("version")
        .is_some_and(|v| v.as_str() != Some("1"))
    {
        return Err(denied());
    }
    let addon = value.get("addon").ok_or_else(denied)?;
    if addon
        .get("env")
        .is_some_and(|v| !v.as_object().is_some_and(serde_json::Map::is_empty))
    {
        return Err(denied());
    }
    if ["config", "inputs", "variables"]
        .iter()
        .any(|k| addon.get(*k).is_some_and(forbidden) || value.get(*k).is_some_and(forbidden))
    {
        return Err(denied());
    }
    let inputs = addon.get("inputs").ok_or_else(denied)?;
    if inputs
        .get("inPlace")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        return Err(denied());
    }
    let op = inputs
        .get("operation")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(denied)?;
    if role == Role::Reader
        && matches!(
            op,
            "merge"
                | "split"
                | "extract-pages"
                | "delete-pages"
                | "reorder"
                | "rotate"
                | "set-metadata"
                | "clear-metadata"
                | "optimize"
                | "encrypt"
                | "decrypt"
        )
    {
        return Err(denied());
    }
    let limits = match addon.pointer("/config/limits") {
        Some(l) => serde_json::from_value::<Limits>(l.clone()).map_err(|_| denied())?,
        None => Limits::default(),
    }
    .validate()?;
    Ok((op.to_owned(), inputs.clone(), limits))
}
pub(crate) fn redact_passwords(value: &mut Value) -> Result<(), noko_redact::RedactionFailure> {
    fn is_password(key: &str) -> bool {
        key.chars()
            .filter(|c| *c != '_' && *c != '-')
            .flat_map(char::to_lowercase)
            .collect::<String>()
            .contains("password")
    }
    fn remove_passwords(value: &mut Value, secrets: &mut Vec<String>) {
        match value {
            Value::Object(map) => {
                map.retain(|key, value| {
                    if is_password(key) {
                        if let Some(secret) = value.as_str().filter(|s| !s.is_empty()) {
                            secrets.push(secret.to_owned());
                        }
                        false
                    } else {
                        remove_passwords(value, secrets);
                        true
                    }
                });
            }
            Value::Array(values) => values.iter_mut().for_each(|v| remove_passwords(v, secrets)),
            _ => {}
        }
    }
    let mut candidate = value.clone();
    let mut secrets = Vec::new();
    remove_passwords(&mut candidate, &mut secrets);
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    for secret in secrets {
        redactor.register_secret(secret);
    }
    candidate.sort_all_objects();
    let serialized =
        serde_json::to_string(&candidate).map_err(|_| noko_redact::RedactionFailure)?;
    let output = redactor.scrub_json_response(&serialized)?;
    *value = serde_json::from_str(&output).map_err(|_| noko_redact::RedactionFailure)?;
    Ok(())
}
pub fn workflow_envelope(
    addon: &Value,
    step_id: &Value,
    operation: &str,
    result: Value,
    outputs: Value,
) -> Result<Value, noko_redact::RedactionFailure> {
    let addon = addon.clone();
    let text = if operation == "text" {
        result
            .get("pages")
            .and_then(Value::as_array)
            .map(|pages| {
                pages
                    .iter()
                    .filter_map(|p| p.get("text").and_then(Value::as_str))
                    .collect::<Vec<_>>()
                    .join("\n")
            })
            .unwrap_or_default()
    } else {
        format!("PDF {operation} completed")
    };
    let has_text = operation == "text"
        && result
            .get("pages")
            .and_then(Value::as_array)
            .is_some_and(|pages| {
                pages.iter().any(|page| {
                    page.get("text")
                        .and_then(Value::as_str)
                        .is_some_and(|text| !text.is_empty())
                })
            });
    let has_failures = (operation == "validate"
        && result.get("valid").and_then(Value::as_bool) == Some(false))
        || result
            .get("pages")
            .and_then(Value::as_array)
            .is_some_and(|pages| {
                pages
                    .iter()
                    .any(|page| page.get("error").is_some_and(|error| !error.is_null()))
            });
    let has_outputs = outputs.as_array().is_some_and(|a| !a.is_empty());
    let mut envelope = json!({"status":"ok","addon":addon,"stepId":step_id,"pdf":{"operation":operation,"result":result,"outputs":outputs},"replyText":text,"when":{"always":true,"has_text":has_text,"has_outputs":has_outputs,"has_failures":has_failures}});
    redact_passwords(&mut envelope)?;
    Ok(envelope)
}

#[cfg(test)]
mod password_redaction_tests {
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn overlapping_adjacent_and_repeated_passwords_are_removed(part in "[a-z]{3,10}") {
            let first = format!("q{part}");
            let second = format!("{part}z");
            let text = format!("q{part}z {first}{second} {first}{first}");
            let mut value = serde_json::json!({"password":first, "nested":{"ownerPassword":second}, "content":text});
            super::redact_passwords(&mut value).unwrap();
            let rendered = value.to_string();
            prop_assert!(!rendered.contains(&first));
            prop_assert!(!rendered.contains(&second));
        }
        #[test]
        fn generated_secrets_do_not_escape(secret in "[a-z]{3,12}") {
            let mut value = serde_json::json!({"password":secret, "content":format!("{secret}{secret}{secret}"), "other":format!("{secret}suffix")});
            super::redact_passwords(&mut value).unwrap();
            prop_assert!(!value.to_string().contains(&secret));
        }
    }
    #[test]
    fn redaction_fails_closed_when_secret_overlaps_marker_or_json_scalar() {
        for secret in ["REDACTED", "0", "1", "null"] {
            let mut value =
                serde_json::json!({"password": secret, "other": 0, "one": 1, "nullValue": null});
            if secret == "REDACTED" {
                value["other"] = serde_json::json!("REDACTED");
            }
            assert!(super::redact_passwords(&mut value).is_err(), "{secret}");
        }
    }
    #[test]
    fn redacts_passwords_in_keys_and_values() {
        let mut value = serde_json::json!({"password":"a/b", "nested":{"a/b":"a%2Fb"}});
        super::redact_passwords(&mut value).unwrap();
        assert!(!value.to_string().contains("a/b"));
        assert!(!value.to_string().contains("a%2Fb"));
    }
}
