use crate::AppleError;
use serde_json::{Value, json};
use std::collections::BTreeMap;

macro_rules! error_codes {
    ($($variant:ident => ($name:literal, $exit:literal)),+ $(,)?) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq)]
        pub enum ErrorCode { $($variant),+ }
        impl ErrorCode {
            #[must_use]
            pub const fn as_str(self) -> &'static str {
                match self { $(Self::$variant => $name),+ }
            }
            #[must_use]
            pub const fn exit_code(self) -> i32 {
                match self { $(Self::$variant => $exit),+ }
            }
        }
    };
}
error_codes! {
    InvalidArgument => ("INVALID_ARGUMENT", 2), InvalidConfig => ("INVALID_CONFIG", 3),
    ConfigNotFound => ("CONFIG_NOT_FOUND", 3), PermissionDenied => ("PERMISSION_DENIED", 4),
    FullDiskAccessRequired => ("FULL_DISK_ACCESS_REQUIRED", 4), MailStoreNotFound => ("MAIL_STORE_NOT_FOUND", 5),
    AppUnavailable => ("APP_UNAVAILABLE", 5), AppleEventTimeout => ("APPLE_EVENT_TIMEOUT", 6),
    Timeout => ("TIMEOUT", 6), NotFound => ("NOT_FOUND", 5), Conflict => ("CONFLICT", 2),
    AmbiguousTarget => ("AMBIGUOUS_TARGET", 2), DomainDisabled => ("DOMAIN_DISABLED", 4),
    WriteDisabledInReader => ("WRITE_DISABLED_IN_READER", 4), PlatformUnavailable => ("PLATFORM_UNAVAILABLE", 5),
    ExcludedByD16 => ("EXCLUDED_BY_D16", 4), UnsupportedOperation => ("UNSUPPORTED_OPERATION", 2),
    GraphqlSyntaxError => ("GRAPHQL_SYNTAX_ERROR", 2), GraphqlValidationError => ("GRAPHQL_VALIDATION_ERROR", 2),
    InvalidDownloadKey => ("INVALID_DOWNLOAD_KEY", 2), FileTooLarge => ("FILE_TOO_LARGE", 2),
    StorageError => ("STORAGE_ERROR", 6), HelperUnavailable => ("HELPER_UNAVAILABLE", 5),
    AudioDeviceUnavailable => ("AUDIO_DEVICE_UNAVAILABLE", 5), WriteOutcomeUnknown => ("WRITE_OUTCOME_UNKNOWN", 6),
    NativeFailure => ("NATIVE_FAILURE", 6), InternalError => ("INTERNAL_ERROR", 1),
}
impl AppleError {
    #[must_use]
    pub fn coded(code: ErrorCode, message: impl Into<String>) -> Self {
        Self::Coded {
            code,
            message: message.into(),
            details: BTreeMap::new(),
        }
    }
    #[must_use]
    pub const fn code(&self) -> ErrorCode {
        match self {
            Self::PlatformUnavailable => ErrorCode::PlatformUnavailable,
            Self::NativeFailure => ErrorCode::NativeFailure,
            Self::ExcludedByD16 => ErrorCode::ExcludedByD16,
            Self::Coded { code, .. } => *code,
        }
    }
    #[must_use]
    pub const fn exit_code(&self) -> i32 {
        self.code().exit_code()
    }
    #[must_use]
    pub fn with_detail(self, key: impl Into<String>, value: impl Into<String>) -> Self {
        let mut error = match self {
            Self::Coded { .. } => self,
            other => Self::coded(other.code(), other.to_string()),
        };
        if let Self::Coded { details, .. } = &mut error {
            details.insert(key.into(), value.into());
        }
        error
    }
}
/// Encoding a secret-bearing response failed; callers must not emit the input.
#[derive(Debug, thiserror::Error)]
pub enum EncodeSecretError {
    #[error("response encoding failed")]
    Serialization(#[from] serde_json::Error),
    #[error(transparent)]
    Redaction(#[from] noko_redact::RedactionFailure),
}

/// JSON response encoder. Secrets are scrubbed by key before serialization.
#[derive(Debug, Clone, Default)]
pub struct Encoder {
    pub pretty: bool,
    redactor: noko_redact::Redactor,
}
impl Encoder {
    #[must_use]
    pub fn new(pretty: bool) -> Self {
        Self {
            pretty,
            redactor: noko_redact::Redactor::new(),
        }
    }
    pub fn register_secret(&mut self, secret: impl Into<String>) {
        self.redactor.register_secret(secret);
    }
    fn encode(&self, mut value: Value) -> Result<String, serde_json::Error> {
        scrub(&mut value, &self.redactor);
        value.sort_all_objects();
        if self.pretty {
            serde_json::to_string_pretty(&value)
        } else {
            serde_json::to_string(&value)
        }
    }
    /// Encode a response while scrubbing caller-supplied secret values.
    pub fn encode_with_secrets(
        &self,
        mut value: Value,
        secrets: &[String],
    ) -> Result<String, EncodeSecretError> {
        let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
        redactor.include_secrets_from(&self.redactor);
        for secret in secrets {
            redactor.register_exact_secret(secret);
        }
        // Sensitive field policy is applied first. The final serialized output
        // is checked with every configured secret, including field names.
        scrub(&mut value, &noko_redact::Redactor::new());
        value.sort_all_objects();
        let rendered = if self.pretty {
            serde_json::to_string_pretty(&value)?
        } else {
            serde_json::to_string(&value)?
        };
        Ok(redactor.scrub_json_response(&rendered)?)
    }

    pub fn encode_ok(&self, value: Value) -> Result<String, serde_json::Error> {
        self.encode(json!({"data": value, "errors": []}))
    }
    pub fn encode_error(&self, error: &AppleError) -> Result<String, serde_json::Error> {
        let details = match error {
            AppleError::Coded { details, .. } => details
                .iter()
                .map(|(key, value)| (key.clone(), clean_message(value)))
                .collect(),
            _ => BTreeMap::new(),
        };
        self.encode(json!({"data": null, "errors": [{"message": clean_message(&error.to_string()), "extensions": {"code": error.code().as_str(), "exitCode": error.exit_code(), "details": details}}]}))
    }
}
fn scrub(value: &mut Value, redactor: &noko_redact::Redactor) {
    match value {
        Value::Object(map) => {
            for (key, value) in map {
                if noko_redact::is_sensitive_key(key) {
                    *value = Value::String("[REDACTED]".into());
                } else {
                    scrub(value, redactor);
                }
            }
        }
        Value::Array(items) => {
            for item in items {
                scrub(item, redactor);
            }
        }
        Value::String(text) => *text = redactor.redact_str(text),
        _ => {}
    }
}

fn clean_message(message: &str) -> String {
    let mut output = message.to_owned();
    while let Some(index) = output.to_ascii_lowercase().find("gateway") {
        output.replace_range(index..index + 7, "service");
    }
    output
}

#[cfg(test)]
mod tests {
    use super::*;
    fn string_fields_contain_no_secret(value: &Value, secret: &str) -> bool {
        match value {
            Value::String(text) => !text.contains(secret),
            Value::Array(items) => items
                .iter()
                .all(|value| string_fields_contain_no_secret(value, secret)),
            Value::Object(map) => map.iter().all(|(key, value)| {
                !key.contains(secret) && string_fields_contain_no_secret(value, secret)
            }),
            Value::Number(_) | Value::Bool(_) => !value.to_string().contains(secret),
            _ => true,
        }
    }
    #[test]
    fn serialized_output_does_not_reconstruct_punctuation() {
        for secret in ["\"", ":", "0", "null", "REDACTED"] {
            let encoder = Encoder::new(false);
            let secrets = vec![secret.to_owned()];
            let result =
                encoder.encode_with_secrets(serde_json::json!({"value": secret}), &secrets);
            if matches!(secret, "\"" | ":" | "REDACTED") {
                assert!(matches!(result, Err(EncodeSecretError::Redaction(_))));
                continue;
            }
            let first = result.expect("safe scalar string can be scrubbed");
            assert!(!first.contains(secret));
            let second = encoder
                .encode_with_secrets(serde_json::from_str(&first).unwrap(), &secrets)
                .unwrap();
            assert_eq!(first, second);
        }
    }

    proptest::proptest! {
        #[test]
        fn generated_encoder_overlap_repetition_and_scalars(part in "[qxyz]{2,8}") {
            let secret = format!("q{part}q");
            let overlap = secret[1..].to_owned();
            let value = json!({"value": format!("prefix:{secret}{secret}{overlap}:suffix")});
            let output = Encoder::new(false).encode_with_secrets(value, &[secret.clone(), overlap.clone()]).expect("safe provider response");
            proptest::prop_assert!(!output.contains(&secret));
            proptest::prop_assert!(!output.contains(&overlap));
            for scalar in ["null", "0", "1"] {
                let value = json!({"value": format!("prefix:{scalar}{scalar}:suffix")});
                let output = Encoder::new(false).encode_with_secrets(value, &[scalar.into()]).expect("safe scalar string");
                proptest::prop_assert!(!output.contains(scalar));
            }
            let result = Encoder::new(false).encode_with_secrets(json!({"value":"REDACTED"}), &["REDACTED".into()]);
            proptest::prop_assert!(matches!(result, Err(EncodeSecretError::Redaction(_))));
        }
    }
    proptest::proptest! {
        #[test]
        fn encode_with_secrets_removes_secrets_from_all_fields(secret in "[a-z]{4,12}", prefix in "[0-9]{0,8}", suffix in "[0-9]{0,8}", pretty in proptest::bool::ANY) {
            let key = format!("{prefix}{secret}{suffix}");
            let value = json!({key: [format!("{prefix}{secret}{suffix}"), {"password":secret.clone()}]});
            let encoded = Encoder::new(pretty).encode_with_secrets(value, std::slice::from_ref(&secret)).expect("safe string fields must scrub");
            let decoded: Value = serde_json::from_str(&encoded).unwrap();
            proptest::prop_assert!(string_fields_contain_no_secret(&decoded, &secret));
        }
    }
    proptest::proptest! {
        #[test]
        fn nested_numeric_and_boolean_secret_forms_are_suppressed(number in proptest::num::i64::ANY, flag in proptest::bool::ANY, pretty in proptest::bool::ANY) {
            let secrets = vec![number.to_string(), flag.to_string()];
            let input = json!({"nested": [{"number": number}, [flag, {"value": format!("{number}-{flag}")}]]});
            let result = Encoder::new(pretty).encode_with_secrets(input, &secrets);
            proptest::prop_assert!(matches!(result, Err(EncodeSecretError::Redaction(_))));
        }
    }
    #[test]
    fn encoded_secret_marker_and_short_tokens_are_suppressed() {
        for secret in ["[REDACTED]", "a", " "] {
            let result = Encoder::new(false).encode_with_secrets(
                json!({"payload": [secret, format!("x{secret}y")]}),
                &[secret.into()],
            );
            if secret == "[REDACTED]" {
                assert!(matches!(result, Err(EncodeSecretError::Redaction(_))));
                continue;
            }
            let encoded = result.expect("short string must scrub");
            let value: Value = serde_json::from_str(&encoded).unwrap();
            assert!(string_fields_contain_no_secret(&value, secret));
        }
    }
    #[test]
    fn encoded_overlapping_and_marker_secrets_reach_fixpoint() {
        for secret in ["a/b", "[REDACTED]", "x[REDACTED]x"] {
            let input = json!({"data": [secret, "a%2Fb", "a%2fb"]});
            let encode = |value| Encoder::new(false).encode_with_secrets(value, &[secret.into()]);
            let result = encode(input);
            if secret == "[REDACTED]" {
                assert!(matches!(result, Err(EncodeSecretError::Redaction(_))));
                continue;
            }
            let first = result.expect("non-marker secret must scrub");
            let second = encode(serde_json::from_str(&first).unwrap()).unwrap();
            assert_eq!(first, second);
            let value: Value = serde_json::from_str(&first).unwrap();
            assert!(string_fields_contain_no_secret(&value, secret));
            if secret == "a/b" {
                assert!(!first.contains("a%2Fb") && !first.contains("a%2fb"));
            }
        }
    }
    #[test]
    fn mixed_case_percent_escapes_are_suppressed() {
        let secret = "a/?:";
        for encoded in ["a%2F%3F%3A", "a%2f%3F%3a", "a%2F%3f%3A"] {
            let first = Encoder::new(false)
                .encode_with_secrets(
                    json!({"payload": encoded, encoded: "value"}),
                    &[secret.into()],
                )
                .unwrap();
            assert!(
                !first
                    .to_ascii_lowercase()
                    .contains(&encoded.to_ascii_lowercase())
            );
            let second = Encoder::new(false)
                .encode_with_secrets(serde_json::from_str(&first).unwrap(), &[secret.into()])
                .unwrap();
            assert_eq!(first, second);
        }
    }
    #[test]
    fn unrepresentable_multi_secret_response_fails_typed() {
        let error = Encoder::new(false)
            .encode_with_secrets(
                json!({"value": null}),
                &["n".into(), "0".into(), "1".into()],
            )
            .unwrap_err();
        assert!(matches!(error, EncodeSecretError::Redaction(_)));
    }
    #[test]
    fn error_codes_and_envelopes() {
        let codes = [
            ErrorCode::InvalidArgument,
            ErrorCode::InvalidConfig,
            ErrorCode::ConfigNotFound,
            ErrorCode::PermissionDenied,
            ErrorCode::FullDiskAccessRequired,
            ErrorCode::MailStoreNotFound,
            ErrorCode::AppUnavailable,
            ErrorCode::AppleEventTimeout,
            ErrorCode::Timeout,
            ErrorCode::NotFound,
            ErrorCode::Conflict,
            ErrorCode::AmbiguousTarget,
            ErrorCode::DomainDisabled,
            ErrorCode::WriteDisabledInReader,
            ErrorCode::PlatformUnavailable,
            ErrorCode::ExcludedByD16,
            ErrorCode::UnsupportedOperation,
            ErrorCode::GraphqlSyntaxError,
            ErrorCode::GraphqlValidationError,
            ErrorCode::InvalidDownloadKey,
            ErrorCode::FileTooLarge,
            ErrorCode::StorageError,
            ErrorCode::HelperUnavailable,
            ErrorCode::AudioDeviceUnavailable,
            ErrorCode::WriteOutcomeUnknown,
            ErrorCode::NativeFailure,
            ErrorCode::InternalError,
        ];
        assert_eq!(codes.len(), 27);
        for code in codes {
            assert!(!code.as_str().is_empty());
            assert!((0..=6).contains(&code.exit_code()));
        }
        let mut encoder = Encoder::new(false);
        encoder.register_secret("sentinel-secret");
        let output = encoder
            .encode_error(&AppleError::coded(
                ErrorCode::InvalidConfig,
                "gateway unavailable",
            ))
            .unwrap();
        assert!(!output.contains("gateway"));
        let detail_output = encoder
            .encode_error(
                &AppleError::coded(ErrorCode::InvalidConfig, "Invalid config")
                    .with_detail("reason", "legacy Gateway unavailable"),
            )
            .unwrap();
        assert!(!detail_output.to_ascii_lowercase().contains("gateway"));
        assert!(detail_output.contains("legacy service unavailable"));
        let normal = encoder
            .encode_error(&AppleError::coded(
                ErrorCode::InvalidConfig,
                "sentinel-secret",
            ))
            .unwrap();
        assert!(!normal.contains("sentinel-secret"));
        let output = encoder
            .encode_with_secrets(
                json!({"message":"sentinel-secret", "secret":"sentinel-secret"}),
                &["sentinel-secret".into()],
            )
            .unwrap();
        assert!(!output.contains("sentinel-secret"));
    }
}
