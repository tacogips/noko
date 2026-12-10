//! CLI adapter for bounded streaming reads.

use std::io::{self, Write};

use noko_plugin_x_cli::{Outcome, ReaderStream, StreamKind, error};
use noko_plugin_x_core::error::XErrorCode;
use noko_plugin_x_read::{
    recent_search::execute::ApiOrigin,
    stream::{StreamError, StreamExecutor},
};

pub(crate) async fn run(command: ReaderStream) -> Result<(), Outcome> {
    let ReaderStream::Run {
        kind,
        max_events,
        duration,
    } = command
    else {
        return Err(error(XErrorCode::ValidationError));
    };
    let token = super::validated_bearer(super::bearer_token)?;
    let kind = match kind {
        StreamKind::Sample => noko_plugin_x_read::stream::StreamKind::Sample,
        StreamKind::Filtered => noko_plugin_x_read::stream::StreamKind::Filtered,
    };
    let stdout = io::stdout();
    let mut output = stdout.lock();
    let secret = token.expose();
    StreamExecutor::new(ApiOrigin::X)
        .run(kind, max_events as u32, duration, &token, |event| {
            let event = std::str::from_utf8(event)
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "invalid stream event"))?;
            let value = redact(event, secret)
                .map_err(|_| io::Error::other("stream event redaction failed"))?;
            output.write_all(value.as_bytes())?;
            output.write_all(b"\n")?;
            output.flush()
        })
        .await
        .map_err(stream_error)
}

fn stream_error(failure: StreamError) -> Outcome {
    let category = match failure {
        StreamError::InvalidAuthorization => XErrorCode::AuthInvalid,
        StreamError::InvalidRequest => XErrorCode::ValidationError,
        StreamError::Transport => XErrorCode::NetworkFailure,
        StreamError::ProviderStatus(status) => super::provider_status(status.as_u16()),
        StreamError::EventTooLarge | StreamError::InvalidEvent => XErrorCode::UpstreamFailure,
        StreamError::Output => XErrorCode::InternalError,
    };
    error(category)
}

fn redact(event: &str, secret: &str) -> Result<String, noko_redact::RedactionFailure> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(secret);
    redactor.scrub_json_response(event)
}

#[cfg(test)]
mod tests {
    #[test]
    fn redact_secret_from_nested_values_and_keys() {
        let event = r#"{"token-value": ["before token-value after"]}"#;
        let output = super::redact(event, "token-value").expect("safe event");
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&output).expect("valid JSON"),
            serde_json::json!({"[REDACTED]": ["before [REDACTED] after"]})
        );
    }

    #[test]
    fn unsafe_marker_secret_fails_closed() {
        assert!(super::redact(r#"{"value":"REDACTED"}"#, "REDACTED").is_err());
    }

    #[test]
    fn repeated_and_adjacent_credentials_do_not_survive_json_output() {
        for secret in ["token", "null", "0", "1", "a/b", "aba"] {
            for separator in ["", " ", "-", "aba"] {
                let input = serde_json::json!({"value": format!("before {secret}{separator}{secret} after")});
                let result = super::redact(&input.to_string(), secret);
                if let Ok(output) = result {
                    let value: serde_json::Value =
                        serde_json::from_str(&output).expect("valid JSON");
                    assert!(!value["value"].as_str().expect("string").contains(secret));
                }
            }
        }
        assert!(super::redact(r#"{"value":"before tokentoken after"}"#, "token").is_ok());
    }

    proptest::proptest! {
        #[test]
        fn overlapping_adjacent_and_repeated_credentials_are_removed(part in "[a-z]{3,8}") {
            let secret = format!("{part}{part}");
            let input = serde_json::json!({"value": format!("before:{part}{part}{part}:{secret}{secret}:after")});
            let output = super::redact(&input.to_string(), &secret).expect("safe JSON");
            proptest::prop_assert!(!output.contains(&secret));
            proptest::prop_assert!(output.contains("[REDACTED]"));
            for scalar in ["null", "0", "1"] {
                let input = serde_json::json!({"value": format!("before {scalar}{scalar} after")});
                let output = super::redact(&input.to_string(), scalar).expect("safe scalar string");
                proptest::prop_assert!(!output.contains(scalar));
                let bare = format!(r#"{{"value":{scalar}}}"#);
                proptest::prop_assert!(super::redact(&bare, scalar).is_err());
            }
        }
    }

    #[test]
    fn transport_failure_maps_to_network_exit_nine() {
        let outcome = super::stream_error(super::StreamError::Transport);
        assert_eq!(outcome.code, 9);
        assert_eq!(outcome.output["error"]["code"], "NETWORK_FAILURE");
    }
}
