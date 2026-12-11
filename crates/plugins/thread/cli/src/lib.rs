#![forbid(unsafe_code)]
//! Shared CLI parsing and output safeguards.
use noko_plugin_thread_core::{
    InvalidInput,
    env::{self, Key},
    redact,
};
use noko_tool_kit::EnvMap;
use std::collections::BTreeMap;

pub const READER_SCOPES: &[&str] = &[
    "threads_basic",
    "threads_profile_discovery",
    "threads_read_replies",
    "threads_manage_insights",
    "threads_keyword_search",
    "threads_manage_mentions",
    "threads_manage_replies",
    "threads_location_tagging",
];
pub const WRITER_SCOPES: &[&str] = &[
    "threads_basic",
    "threads_content_publish",
    "threads_manage_replies",
    "threads_delete",
    "threads_location_tagging",
    "threads_share_to_instagram",
];
/// Parse long flags in attached or separated form; reject malformed tokens.
pub fn options(args: &[String]) -> Result<BTreeMap<String, String>, InvalidInput> {
    use noko_cliargs::{Token, classify_arg};
    let mut result = BTreeMap::new();
    let mut index = 0;
    while index < args.len() {
        let (key, value) = match classify_arg(&args[index]) {
            Token::AttachedValue { flag, value } => (flag, value),
            Token::LongFlag(flag) => {
                let value = if let Some(next) = args.get(index + 1) {
                    if matches!(classify_arg(next), Token::Positional(_))
                        || (next.starts_with('-') && next.parse::<f64>().is_ok())
                    {
                        index += 1;
                        next.clone()
                    } else if matches!(flag.as_str(), "unverified" | "ghost-post" | "spoiler-media")
                    {
                        "true".into()
                    } else {
                        return Err(InvalidInput);
                    }
                } else {
                    if matches!(flag.as_str(), "unverified" | "ghost-post" | "spoiler-media") {
                        "true".into()
                    } else {
                        return Err(InvalidInput);
                    }
                };
                (flag, value)
            }
            _ => return Err(InvalidInput),
        };
        if key.is_empty() || !key.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
            return Err(InvalidInput);
        }
        result.insert(key, value);
        index += 1;
    }
    Ok(result)
}
/// Resolve a flag with an explicit environment fallback.
pub fn resolve(
    o: &BTreeMap<String, String>,
    env: &EnvMap,
    name: &str,
    key: Key,
) -> Result<Option<String>, InvalidInput> {
    let configured = env::resolve(env, key)?;
    Ok(o.get(name)
        .map(String::as_str)
        .or(configured)
        .filter(|v| !v.is_empty())
        .map(str::to_owned))
}
/// All configured secret material used to sanitize output.
pub fn secrets(env: &EnvMap, o: &BTreeMap<String, String>) -> Result<Vec<String>, InvalidInput> {
    let mut values = Vec::new();
    for (name, key) in [
        ("access-token", Key::AccessToken),
        ("app-access-token", Key::AppAccessToken),
        ("client-secret", Key::AppSecret),
        ("input-token", Key::InputToken),
        ("code", Key::AuthCode),
        ("expected-token", Key::WebhookVerifyToken),
    ] {
        if let Some(value) = resolve(o, env, name, key)? {
            values.push(value);
        }
    }
    for name in ["verify-token", "short-lived-token", "code", "code-verifier"] {
        if let Some(value) = o.get(name).filter(|s| !s.is_empty()) {
            values.push(value.clone());
        }
    }
    Ok(values)
}
/// A provider response could not be parsed or safely redacted.
#[derive(Debug, thiserror::Error)]
pub enum SafeJsonError {
    #[error("invalid Threads input")]
    InvalidInput,
    #[error(transparent)]
    Redaction(#[from] redact::RedactionFailure),
}

/// Render successful provider JSON, removing credential fields and configured secrets.
pub fn safe_json(
    bytes: &[u8],
    secrets: &[String],
    allow_tokens: bool,
) -> Result<String, SafeJsonError> {
    let mut value: serde_json::Value =
        serde_json::from_slice(bytes).map_err(|_| SafeJsonError::InvalidInput)?;
    if !allow_tokens {
        fn clean(v: &mut serde_json::Value) {
            match v {
                serde_json::Value::Object(map) => {
                    for (key, value) in map.iter_mut() {
                        if matches!(
                            key.as_str(),
                            "access_token" | "client_secret" | "input_token"
                        ) {
                            *value = serde_json::Value::String("[REDACTED]".into());
                        } else {
                            clean(value);
                        }
                    }
                }
                serde_json::Value::Array(items) => {
                    for item in items {
                        clean(item);
                    }
                }
                _ => (),
            }
        }
        clean(&mut value);
    }
    value.sort_all_objects();
    let output = serde_json::to_string_pretty(&value).map_err(|_| SafeJsonError::InvalidInput)?;
    let refs = secrets.iter().map(String::as_str).collect::<Vec<_>>();
    let output = if allow_tokens {
        output
    } else {
        redact::scrub(&output, &refs)?
    };
    let scrubbed = redact::scrub_json(&output, &refs)?;
    if allow_tokens {
        let sanitized: serde_json::Value = serde_json::from_str(&scrubbed)
            .map_err(|_| SafeJsonError::Redaction(redact::RedactionFailure))?;
        for key in ["access_token", "refresh_token"] {
            if value.get(key) != sanitized.get(key) {
                return Err(SafeJsonError::Redaction(redact::RedactionFailure));
            }
        }
    }
    Ok(scrubbed)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn success_output_encoded_and_marker_secrets_are_not_reconstructed() {
        for secret in ["a/b", "[REDACTED]", "x[REDACTED]x"] {
            let input = serde_json::json!({"data": [secret, "a%2Fb", "a%2fb"]}).to_string();
            let Ok(first) = safe_json(input.as_bytes(), &[secret.into()], false) else {
                assert_eq!(secret, "[REDACTED]");
                continue;
            };
            assert!(!first.contains(secret));
            if secret == "a/b" {
                assert!(!first.contains("a%2Fb") && !first.contains("a%2fb"));
            }
            if !first.is_empty() {
                assert_eq!(
                    safe_json(first.as_bytes(), &[secret.into()], false).unwrap(),
                    first
                );
            }
        }
    }
    #[test]
    fn token_response_rejects_unsafe_redaction() {
        let failure = safe_json(
            br#"{"access_token":"new","message":"REDACTED"}"#,
            &["REDACTED".into()],
            true,
        );
        assert!(matches!(failure, Err(SafeJsonError::Redaction(_))));
        let output = safe_json(
            br#"{"access_token":"fresh","message":"old-token"}"#,
            &["old-token".into()],
            true,
        )
        .unwrap();
        assert!(output.contains("fresh"));
        assert!(!output.contains("old-token"));
        assert!(matches!(
            safe_json(
                br#"{"access_token":"old-token"}"#,
                &["old-token".into()],
                true
            ),
            Err(SafeJsonError::Redaction(_))
        ));
    }
    #[test]
    fn scrubs_success_output() {
        let output = safe_json(
            br#"{"access_token":"aaa","other":"secret"}"#,
            &["secret".into()],
            false,
        )
        .unwrap();
        assert!(!output.contains("aaa"));
        assert!(!output.contains("secret"));
        assert!(
            safe_json(br#"{"access_token":"aaa"}"#, &[], true)
                .unwrap()
                .contains("aaa")
        );
    }
    #[test]
    fn accepts_option_forms_and_registers_attached_secrets() {
        let args = [
            "--value=--note=a",
            "--text=",
            "--ghost-post",
            "--latitude",
            "-23.5",
            "--access-token=private-token",
            "--reply-control",
            "mentioned_only",
        ]
        .map(str::to_owned);
        let parsed = options(&args).unwrap();
        assert_eq!(parsed["value"], "--note=a");
        assert_eq!(parsed["text"], "");
        assert_eq!(parsed["ghost-post"], "true");
        assert_eq!(parsed["latitude"], "-23.5");
        assert_eq!(parsed["reply-control"], "mentioned_only");
        let env = EnvMap::new();
        assert_eq!(
            resolve(&parsed, &env, "access-token", Key::AccessToken)
                .unwrap()
                .as_deref(),
            Some("private-token")
        );
        assert!(
            secrets(&env, &parsed)
                .unwrap()
                .contains(&"private-token".to_owned())
        );
    }
    #[test]
    fn rejects_malformed_option_tokens() {
        for value in ["--=bad", "--", "-x", "stray"] {
            assert!(options(&[value.into()]).is_err(), "{value}");
        }
        assert!(options(&["--foo".into(), "-x".into()]).is_err());
    }
}
