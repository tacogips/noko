use std::collections::BTreeMap;

use noko_redact::{RedactionFailure, Redactor, is_sensitive_key};
use serde_json::Value;

/// Scrub a final JSON response using configured and environment credentials.
pub fn scrub_output(
    value: &Value,
    args: &[String],
    env: &BTreeMap<String, String>,
) -> Result<String, RedactionFailure> {
    let (_, config, _) = crate::llm_config::options(args, env).map_err(|_| RedactionFailure)?;
    let mut redactor = Redactor::with_min_secret_len(1);
    collect(&config, &mut redactor);
    let llm = noko_plugin_web_core::llm_config::LlmConfig::from_document(&config)
        .map_err(|_| RedactionFailure)?;
    if let Some(secret) = llm
        .and_then(|config| config.api_key_env)
        .and_then(|name| env.get(&name))
    {
        redactor.register_exact_secret(secret);
    }
    register_environment(env, &mut redactor);
    let mut value = value.clone();
    value.sort_all_objects();
    let json = serde_json::to_string(&value).map_err(|_| RedactionFailure)?;
    redactor.scrub_json_response(&json)
}

fn register_environment(env: &BTreeMap<String, String>, redactor: &mut Redactor) {
    for (key, secret) in env {
        let upper = key.to_ascii_uppercase();
        if ["TOKEN", "SECRET", "PASSWORD", "API_KEY"]
            .iter()
            .any(|part| upper.contains(part))
        {
            redactor.register_exact_secret(secret);
        }
    }
}

fn collect(value: &Value, redactor: &mut Redactor) {
    match value {
        Value::Object(fields) => {
            for (key, value) in fields {
                if is_sensitive_key(key) {
                    collect_secret(value, redactor);
                } else {
                    collect(value, redactor);
                }
            }
        }
        Value::Array(values) => values.iter().for_each(|value| collect(value, redactor)),
        _ => {}
    }
}

fn collect_secret(value: &Value, redactor: &mut Redactor) {
    match value {
        Value::String(secret) => redactor.register_exact_secret(secret),
        Value::Array(values) => values
            .iter()
            .for_each(|value| collect_secret(value, redactor)),
        Value::Object(fields) => fields
            .values()
            .for_each(|value| collect_secret(value, redactor)),
        scalar => redactor.register_exact_secret(scalar.to_string()),
    }
}

pub(crate) fn scrub(
    value: &Value,
    env: &BTreeMap<String, String>,
) -> Result<Value, RedactionFailure> {
    let mut redactor = Redactor::with_min_secret_len(1);
    collect(value, &mut redactor);
    register_environment(env, &mut redactor);
    let mut filtered = redactor.redact_json(value);
    filtered.sort_all_objects();
    let json = serde_json::to_string(&filtered).map_err(|_| RedactionFailure)?;
    let safe = redactor.scrub_json_response(&json)?;
    serde_json::from_str(&safe).map_err(|_| RedactionFailure)
}

#[cfg(test)]
mod tests {
    use super::*;

    proptest::proptest! {
        #[test]
        fn final_output_removes_overlapping_adjacent_repeated_and_scalar_secrets(part in "[a-z]{3,8}") {
            let first = format!("{part}tail");
            let second = format!("tail{part}");
            let env = BTreeMap::from([
                ("FIRST_TOKEN".into(), first.clone()),
                ("SECOND_SECRET".into(), second.clone()),
            ]);
            let value = serde_json::json!({"result": format!("prefix:{first}{second}:{first}{first}:suffix")});
            let output = scrub_output(&value, &[], &env).expect("safe response");
            proptest::prop_assert!(!output.contains(&first));
            proptest::prop_assert!(!output.contains(&second));
            for scalar in ["null", "0", "1"] {
                let env = BTreeMap::from([("API_KEY".into(), scalar.into())]);
                let value = serde_json::json!({"result": format!("prefix:{scalar}{scalar}:suffix")});
                let output = scrub_output(&value, &[], &env).expect("safe scalar response");
                proptest::prop_assert!(!output.contains(scalar));
            }
        }
    }

    #[test]
    fn config_masks_credentials_and_echoes() {
        let value =
            serde_json::json!({"api_key":"abc", "other":"prefix abc", "nested":{"token":"xyz"}});
        let output = scrub(&value, &BTreeMap::new()).unwrap().to_string();
        assert!(!output.contains("abc"));
        assert!(!output.contains("xyz"));
    }

    #[test]
    fn unsafe_marker_conflict_fails_closed() {
        let value = serde_json::json!({"token":"REDACTED"});
        assert_eq!(scrub(&value, &BTreeMap::new()), Err(RedactionFailure));
    }
}
