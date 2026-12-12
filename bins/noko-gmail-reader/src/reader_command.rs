//! Shared reader command execution for the production entrypoint and process tests.
use noko_plugin_gmail_core::message::{MessageError, MessageTransport};
use tokio_util::sync::CancellationToken;

pub async fn execute(
    args: &[String],
    token: &str,
    client: &impl MessageTransport,
    cancel: &CancellationToken,
) -> Result<String, MessageError> {
    let mut output =
        noko_plugin_gmail_core::message::run_reader(args, token, client, cancel).await?;
    output.sort_all_objects();
    let output = output.to_string();
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret(token);
    Ok(redactor.scrub_json_response(&output)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use http::{HeaderMap, StatusCode};
    use noko_plugin_gmail_core::client::{GmailHttpError, GmailResponse};
    use std::{future::Future, pin::Pin};

    struct MockProvider(&'static str);
    impl MessageTransport for MockProvider {
        fn get<'a>(
            &'a self,
            _: &'a str,
            _: HeaderMap,
            _: &'a CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<GmailResponse, GmailHttpError>> + Send + 'a>>
        {
            Box::pin(async move {
                Ok(GmailResponse {
                    status: StatusCode::OK,
                    headers: HeaderMap::new(),
                    body: format!(
                        r#"{{"id":"abc","threadId":"thread","snippet":"before {} after"}}"#,
                        self.0
                    )
                    .into_bytes(),
                })
            })
        }
    }

    #[tokio::test]
    async fn message_output_scrubs_active_token_and_fails_closed() {
        let args = ["message", "get", "--id", "abc"].map(str::to_owned);
        let cancel = CancellationToken::new();
        let output = super::execute(&args, "a/b", &MockProvider(r"a\u002fb"), &cancel)
            .await
            .unwrap();
        let value: serde_json::Value = serde_json::from_str(&output).unwrap();
        assert!(!value.to_string().contains("a/b"));
        assert!(value.to_string().contains("[REDACTED]"));
        let plain = super::execute(&args, "zz", &MockProvider("text"), &cancel)
            .await
            .unwrap();
        assert!(plain.starts_with(r#"{"data":{"#), "{plain}");
        assert!(plain.ends_with(r#""ok":true}"#), "{plain}");
        let result = super::execute(&args, "REDACTED", &MockProvider("REDACTED"), &cancel).await;
        assert!(matches!(result, Err(MessageError::Redaction(_))));
    }
}
