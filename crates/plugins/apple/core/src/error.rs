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
    ) -> Result<String, serde_json::Error> {
        let mut redactor = noko_redact::Redactor::new();
        redactor.register_env_values(secrets.iter().cloned());
        scrub(&mut value, &redactor);
        if self.pretty {
            serde_json::to_string_pretty(&value)
        } else {
            serde_json::to_string(&value)
        }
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
