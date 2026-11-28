use crate::{OAuthError, encode_form, percent_encode_rfc3986};
use bytes::Bytes;
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, HttpxError, RedirectPolicy};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

#[derive(Clone)]
pub struct TokenRequest {
    pub url: String,
    pub form: Vec<(String, String)>,
    pub accept_json: bool,
}
#[derive(Clone)]
pub struct TokenResponse {
    pub status: u16,
    pub body: Vec<u8>,
}
impl std::fmt::Debug for TokenRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TokenRequest")
            .field("url", &"[REDACTED]")
            .field("form", &"[REDACTED]")
            .field("accept_json", &self.accept_json)
            .finish()
    }
}
impl std::fmt::Debug for TokenResponse {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TokenResponse")
            .field("status", &self.status)
            .field("body", &"[REDACTED]")
            .finish()
    }
}
pub trait HttpTransport: Send + Sync {
    fn post_form<'a>(
        &'a self,
        request: TokenRequest,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>>;
}
pub struct HttpxOAuthTransport {
    client: HttpxClient,
}
impl Default for HttpxOAuthTransport {
    fn default() -> Self {
        Self::new()
    }
}
impl HttpxOAuthTransport {
    pub fn new() -> Self {
        Self {
            client: HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                ..ClientOptions::default()
            }),
        }
    }
}
impl HttpTransport for HttpxOAuthTransport {
    fn post_form<'a>(
        &'a self,
        request: TokenRequest,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>> {
        Box::pin(async move {
            if cancel.is_cancelled() {
                return Err(OAuthError::Cancelled);
            }
            let mut builder = http::Request::post(&request.url).header(
                http::header::CONTENT_TYPE,
                "application/x-www-form-urlencoded",
            );
            if request.accept_json {
                builder = builder.header(http::header::ACCEPT, "application/json");
            }
            let req = builder
                .body(Bytes::from(encode_form(&request.form)))
                .map_err(|e| OAuthError::InvalidInput(e.to_string()))?;
            let response = self
                .client
                .execute(req, &cancel)
                .await
                .map_err(|e| match e {
                    HttpxError::RedirectRefused { .. } => OAuthError::RedirectRefused,
                    HttpxError::Cancelled => OAuthError::Cancelled,
                    _ if cancel.is_cancelled() => OAuthError::Cancelled,
                    _ => OAuthError::Transport(e.to_string()),
                })?;
            if response.status().is_redirection() {
                return Err(OAuthError::RedirectRefused);
            }
            let status = response.status().as_u16();
            let body = tokio::select! { biased; () = cancel.cancelled() => return Err(OAuthError::Cancelled), result = noko_httpx::read_body(response, 1_048_576) => result };
            let body = body.map_err(|e| match e {
                HttpxError::BodyTooLarge { .. } => OAuthError::ResponseTooLarge,
                _ => OAuthError::Transport(e.to_string()),
            })?;
            Ok(TokenResponse { status, body })
        })
    }
}
pub async fn post_form(
    transport: &dyn HttpTransport,
    request: TokenRequest,
    cancel: CancellationToken,
) -> Result<TokenResponse, OAuthError> {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    let mut whitespace_secrets: Vec<String> = request
        .form
        .iter()
        .map(|(_, value)| value)
        .filter(|value| !value.is_empty() && value.trim().is_empty())
        .cloned()
        .collect();
    for (_, value) in &request.form {
        register_secret(&mut redactor, value);
    }
    sort_whitespace(&mut whitespace_secrets);
    let result = transport.post_form(request, cancel).await;
    match result {
        Ok(response) if !(200..300).contains(&response.status) => {
            let body = String::from_utf8_lossy(&response.body);
            let scrubbed =
                if let Ok(value) = serde_json::from_slice::<serde_json::Value>(&response.body) {
                    register_json_secrets(&mut redactor, &mut whitespace_secrets, &value);
                    sort_whitespace(&mut whitespace_secrets);
                    serde_json::to_string(&redact_json_value(&redactor, &whitespace_secrets, value))
                        .unwrap_or_else(|_| scrub(&redactor, &whitespace_secrets, &body))
                } else {
                    scrub(&redactor, &whitespace_secrets, &body)
                };
            let excerpt: String = scrubbed.chars().take(500).collect();
            Err(OAuthError::Transport(format!(
                "HTTP {}: {excerpt}",
                response.status
            )))
        }
        Err(OAuthError::Transport(message)) => {
            let scrubbed = scrub(&redactor, &whitespace_secrets, &message);
            Err(OAuthError::Transport(scrubbed.chars().take(500).collect()))
        }
        other => other,
    }
}
fn scrub(redactor: &noko_redact::Redactor, whitespace_secrets: &[String], text: &str) -> String {
    let mut scrubbed = redactor.redact_str(text);
    for secret in whitespace_secrets {
        scrubbed = scrubbed.replace(secret, "[REDACTED]");
    }
    scrubbed
}
fn register_json_secrets(
    redactor: &mut noko_redact::Redactor,
    whitespace_secrets: &mut Vec<String>,
    value: &serde_json::Value,
) {
    match value {
        serde_json::Value::Object(map) => {
            for (key, value) in map {
                if is_oauth_secret_key(key)
                    && let Some(secret) = value.as_str()
                {
                    if !secret.is_empty() && secret.trim().is_empty() {
                        whitespace_secrets.push(secret.to_owned());
                    }
                    register_secret(redactor, secret);
                }
                register_json_secrets(redactor, whitespace_secrets, value);
            }
        }
        serde_json::Value::Array(values) => {
            for value in values {
                register_json_secrets(redactor, whitespace_secrets, value);
            }
        }
        _ => {}
    }
}

fn register_secret(redactor: &mut noko_redact::Redactor, secret: &str) {
    redactor.register_secret(secret.to_owned());
    let encoded = percent_encode_rfc3986(secret);
    if !secret.is_empty() && encoded != secret {
        redactor.register_secret(encoded);
    }
}

fn sort_whitespace(secrets: &mut Vec<String>) {
    secrets.sort_by_key(|s| std::cmp::Reverse(s.len()));
    secrets.dedup();
}

fn is_oauth_secret_key(key: &str) -> bool {
    matches!(
        key,
        "code" | "code_verifier" | "refresh_token" | "client_secret" | "access_token"
    ) || noko_redact::is_sensitive_key(key)
}

fn redact_json_value(
    redactor: &noko_redact::Redactor,
    whitespace: &[String],
    value: serde_json::Value,
) -> serde_json::Value {
    match value {
        serde_json::Value::Object(map) => serde_json::Value::Object(
            map.into_iter()
                .map(|(key, value)| {
                    let value = if is_oauth_secret_key(&key) {
                        serde_json::Value::String("[REDACTED]".to_owned())
                    } else {
                        redact_json_value(redactor, whitespace, value)
                    };
                    (key, value)
                })
                .collect(),
        ),
        serde_json::Value::Array(values) => serde_json::Value::Array(
            values
                .into_iter()
                .map(|v| redact_json_value(redactor, whitespace, v))
                .collect(),
        ),
        serde_json::Value::String(value) => {
            serde_json::Value::String(scrub(redactor, whitespace, &value))
        }
        other => other,
    }
}
