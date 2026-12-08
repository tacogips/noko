//! Async provider dispatch for direct Notion mutations.
use crate::mutations::build_request;
use bytes::Bytes;
use http::Request;
use noko_httpx::Outcome;
use noko_plugin_notion_core::transport::Transport;
use noko_plugin_notion_core::{
    DEFAULT_MAX_BODY_BYTES, classify_notion_failure, retry_after_seconds,
};
use serde_json::{Map, Value};
use tokio_util::sync::CancellationToken;

/// Mutation failure with explicit effect and retry disposition.
#[derive(Debug)]
pub struct DispatchError {
    pub message: String,
    pub outcome: Outcome,
    pub retryable: bool,
    pub retry_after: Option<u32>,
}

/// Build and perform a supported mutation once, without following redirects.
pub async fn execute_mutation(
    name: &str,
    arguments: &Map<String, Value>,
    token: &str,
    cancel: &CancellationToken,
) -> Result<Value, DispatchError> {
    execute_mutation_with(name, arguments, token, cancel, &Destination::default()).await
}

#[derive(Default)]
pub(crate) struct Destination {
    #[cfg(test)]
    pub(crate) loopback: Option<String>,
}

impl Destination {
    /// The public-only transport, except for a test-build loopback fixture.
    fn transport(&self) -> Transport {
        #[cfg(test)]
        if self.loopback.is_some() {
            return Transport::loopback_fixture();
        }
        Transport::new()
    }
}

pub(crate) async fn execute_mutation_with(
    name: &str,
    arguments: &Map<String, Value>,
    token: &str,
    cancel: &CancellationToken,
    destination: &Destination,
) -> Result<Value, DispatchError> {
    let request = build_request(name, arguments, token).map_err(|error| DispatchError {
        message: error.to_string(),
        outcome: Outcome::NotDispatched,
        retryable: false,
        retry_after: None,
    })?;
    execute_request_with(request, cancel, destination).await
}

/// Execute a prebuilt mutation request and classify provider failures.
pub async fn execute_request(
    request: Request<Bytes>,
    cancel: &CancellationToken,
) -> Result<Value, DispatchError> {
    execute_request_with(request, cancel, &Destination::default()).await
}

pub(crate) async fn execute_request_with(
    request: Request<Bytes>,
    cancel: &CancellationToken,
    destination: &Destination,
) -> Result<Value, DispatchError> {
    #[cfg(test)]
    let mut request = request;
    #[cfg(test)]
    if let Some(origin) = &destination.loopback {
        let source = url::Url::parse(&request.uri().to_string()).expect("production URL");
        assert_eq!(source.scheme(), "https");
        assert_eq!(source.host_str(), Some("api.notion.com"));
        assert!(source.path().starts_with("/v1/"));
        let target = url::Url::parse(origin).expect("loopback origin");
        assert_eq!(target.scheme(), "http");
        assert_eq!(target.host_str(), Some("127.0.0.1"));
        assert_eq!(target.path(), "/");
        assert!(target.query().is_none() && target.fragment().is_none());
        *request.uri_mut() = format!(
            "{}{}",
            origin.trim_end_matches('/'),
            request.uri().path_and_query().unwrap()
        )
        .parse()
        .unwrap();
    }
    let response = destination
        .transport()
        .execute(request, cancel, DEFAULT_MAX_BODY_BYTES)
        .await
        .map_err(|error| DispatchError {
            message: "Notion transport failed".into(),
            outcome: error.outcome,
            retryable: false,
            retry_after: None,
        })?;
    let status = response.status;
    let body: Value = serde_json::from_slice(&response.body).unwrap_or(Value::Null);
    if status.is_success() {
        return if body.is_null() && !response.body.is_empty() {
            Err(DispatchError {
                message: "invalid provider response".into(),
                outcome: Outcome::Unknown,
                retryable: false,
                retry_after: None,
            })
        } else {
            Ok(body)
        };
    }
    let outcome = if status.is_client_error() {
        Outcome::Rejected
    } else {
        Outcome::Unknown
    };
    let failure = classify_notion_failure(
        Some(outcome),
        Some(status.as_u16()),
        body.get("code").and_then(Value::as_str),
    );
    let retry_after = if failure.retryable {
        response
            .headers
            .get(http::header::RETRY_AFTER)
            .and_then(|v| v.to_str().ok())
            .and_then(retry_after_seconds)
    } else {
        None
    };
    Err(DispatchError {
        message: format!("Notion request failed with HTTP {}", status.as_u16()),
        outcome: failure.outcome,
        retryable: failure.retryable,
        retry_after,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};
    async fn patch_fixture(server: &MockServer) -> DispatchError {
        let request = Request::patch("https://api.notion.com/v1/pages/fixture")
            .body(Bytes::new())
            .unwrap();
        let destination = Destination {
            loopback: Some(server.uri()),
        };
        execute_request_with(request, &CancellationToken::new(), &destination)
            .await
            .unwrap_err()
    }
    #[tokio::test]
    async fn rejected_rate_limit_is_retryable_and_bounded() {
        let server = MockServer::start().await;
        Mock::given(method("PATCH"))
            .respond_with(
                ResponseTemplate::new(429)
                    .insert_header("Retry-After", "86401")
                    .set_body_json(serde_json::json!({"code":"rate_limited"})),
            )
            .mount(&server)
            .await;
        let error = patch_fixture(&server).await;
        assert_eq!(error.outcome, Outcome::Rejected);
        assert!(error.retryable);
        assert_eq!(error.retry_after, None);
    }
    #[tokio::test]
    async fn server_error_is_unknown_and_never_retryable() {
        let server = MockServer::start().await;
        Mock::given(method("PATCH"))
            .respond_with(ResponseTemplate::new(500))
            .mount(&server)
            .await;
        let error = patch_fixture(&server).await;
        assert_eq!(error.outcome, Outcome::Unknown);
        assert!(!error.retryable);
    }
}
