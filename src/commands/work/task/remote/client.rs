use noko_httpx::{ClientOptions, HttpxClient, JsonPost, RedirectPolicy};
use serde_json::Value;
use std::{future::Future, pin::Pin, time::Duration};
use tokio_util::sync::CancellationToken;

pub(super) type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;
#[derive(Debug)]
pub(super) enum ClientError {
    Transport,
    Status(u16),
    Graphql(Vec<String>),
    Invalid,
}
impl std::fmt::Display for ClientError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Transport => write!(f, "transport error"),
            Self::Status(s) => write!(f, "HTTP status {s}"),
            Self::Graphql(codes) => write!(f, "GraphQL error codes: {}", codes.join(", ")),
            Self::Invalid => write!(f, "invalid GraphQL response"),
        }
    }
}
pub(super) trait GraphqlTransport: Send + Sync {
    fn post(&self, query: &str, variables: Value) -> BoxFuture<'_, Result<Value, ClientError>>;
}
pub(super) struct Client {
    client: HttpxClient,
    endpoint: url::Url,
    token: String,
}
impl Client {
    pub(super) fn new(endpoint: url::Url, token: String) -> Self {
        Self {
            client: HttpxClient::new(ClientOptions {
                timeout: Some(Duration::from_secs(30)),
                header_timeout: Some(Duration::from_secs(10)),
                redirect: RedirectPolicy::RefuseRedirects,
                ip_guard: None,
                tls_config: None,
            }),
            endpoint,
            token,
        }
    }
}
impl GraphqlTransport for Client {
    fn post(&self, query: &str, variables: Value) -> BoxFuture<'_, Result<Value, ClientError>> {
        let body = serde_json::json!({"query":query,"variables":variables})
            .to_string()
            .into_bytes();
        Box::pin(async move {
            let response = self
                .client
                .post_json(
                    JsonPost {
                        url: &self.endpoint,
                        bearer: Some(&self.token),
                        body,
                        max_response_bytes: 8 * 1024 * 1024,
                    },
                    &CancellationToken::new(),
                )
                .await
                .map_err(|_| ClientError::Transport)?;
            if !(200..300).contains(&response.status) {
                return Err(ClientError::Status(response.status));
            }
            let value: Value =
                serde_json::from_slice(&response.body).map_err(|_| ClientError::Invalid)?;
            if let Some(errors) = value.get("errors").and_then(Value::as_array)
                && !errors.is_empty()
            {
                return Err(ClientError::Graphql(
                    errors
                        .iter()
                        .filter_map(|e| e.pointer("/extensions/code").and_then(Value::as_str))
                        .map(safe_code)
                        .collect(),
                ));
            }
            value.get("data").cloned().ok_or(ClientError::Invalid)
        })
    }
}
pub(super) fn payload<'a>(data: &'a Value, key: &str) -> Result<&'a Value, ClientError> {
    let value = data.get(key).ok_or(ClientError::Invalid)?;
    if let Some(errors) = value.get("errors").and_then(Value::as_array)
        && !errors.is_empty()
    {
        return Err(ClientError::Graphql(
            errors
                .iter()
                .filter_map(|e| e.get("code").and_then(Value::as_str))
                .map(safe_code)
                .collect(),
        ));
    }
    Ok(value)
}

fn safe_code(value: &str) -> String {
    match value {
        "not_found" | "invalid_input" | "conflict" | "unauthorized" | "internal" => {
            value.to_owned()
        }
        _ => "unknown".to_owned(),
    }
}
