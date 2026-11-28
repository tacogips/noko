//! Google OAuth token exchange with structured provider errors.
use noko_oauth::{HttpTransport, HttpxOAuthTransport, OAuthError, SecretString, TokenRequest};
use serde::Deserialize;
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

const TOKEN_URI: &str = "https://oauth2.googleapis.com/token";
const MAX_BODY: usize = 1_048_576;

pub struct OAuthClient {
    transport: Arc<dyn HttpTransport>,
    token_uri: String,
}
#[derive(Debug)]
pub struct OAuthTokenResponse {
    pub access_token: SecretString,
    pub refresh_token: Option<SecretString>,
    pub expires_in: Option<u64>,
    pub scope: Option<String>,
    pub token_type: Option<String>,
}
#[derive(Debug)]
pub struct OAuthErrorDetail {
    pub oauth_error: String,
    pub oauth_error_subtype: Option<String>,
    pub reauthentication_required: bool,
    pub automatic_retry: bool,
    pub status: u16,
    pub diagnostic: String,
}
#[derive(Debug, thiserror::Error)]
pub enum OAuthClientError {
    #[error("reauthentication required: {0:?}")]
    ReauthRequired(OAuthErrorDetail),
    #[error("provider rejected request: {0:?}")]
    ProviderRejected(OAuthErrorDetail),
    #[error("redirect refused")]
    RedirectRefused,
    #[error("cancelled")]
    Cancelled,
    #[error("response too large")]
    ResponseTooLarge,
    #[error("invalid response: {0}")]
    InvalidResponse(String),
    #[error("transport error: {0}")]
    Transport(String),
}
#[derive(Deserialize)]
struct TokenBody {
    access_token: String,
    refresh_token: Option<String>,
    expires_in: Option<u64>,
    scope: Option<String>,
    token_type: Option<String>,
}
impl Default for OAuthClient {
    fn default() -> Self {
        Self::new(Arc::new(HttpxOAuthTransport::new()), TOKEN_URI)
    }
}
impl OAuthClient {
    pub fn new(transport: Arc<dyn HttpTransport>, token_uri: impl Into<String>) -> Self {
        Self {
            transport,
            token_uri: token_uri.into(),
        }
    }
    pub async fn exchange_code(
        &self,
        client_id: &str,
        client_secret: &SecretString,
        code: &SecretString,
        redirect_uri: &str,
        code_verifier: &SecretString,
        cancel: CancellationToken,
    ) -> Result<OAuthTokenResponse, OAuthClientError> {
        self.post(
            vec![
                ("grant_type", "authorization_code"),
                ("client_id", client_id),
                ("client_secret", client_secret.expose_secret()),
                ("code", code.expose_secret()),
                ("redirect_uri", redirect_uri),
                ("code_verifier", code_verifier.expose_secret()),
            ],
            cancel,
        )
        .await
    }
    pub async fn refresh_token(
        &self,
        client_id: &str,
        client_secret: &SecretString,
        refresh_token: &SecretString,
        cancel: CancellationToken,
    ) -> Result<OAuthTokenResponse, OAuthClientError> {
        self.post(
            vec![
                ("grant_type", "refresh_token"),
                ("client_id", client_id),
                ("client_secret", client_secret.expose_secret()),
                ("refresh_token", refresh_token.expose_secret()),
            ],
            cancel,
        )
        .await
    }
    pub async fn exchange_jwt_assertion(
        &self,
        assertion: &SecretString,
        cancel: CancellationToken,
    ) -> Result<OAuthTokenResponse, OAuthClientError> {
        self.post(
            vec![
                ("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"),
                ("assertion", assertion.expose_secret()),
            ],
            cancel,
        )
        .await
    }
    async fn post(
        &self,
        form: Vec<(&str, &str)>,
        cancel: CancellationToken,
    ) -> Result<OAuthTokenResponse, OAuthClientError> {
        let secrets: Vec<String> = form
            .iter()
            .filter(|(key, _)| {
                matches!(
                    *key,
                    "client_secret" | "code" | "code_verifier" | "refresh_token" | "assertion"
                )
            })
            .map(|(_, value)| (*value).to_owned())
            .filter(|v| !v.is_empty())
            .collect();
        let request = TokenRequest {
            url: self.token_uri.clone(),
            form: form
                .into_iter()
                .map(|(k, v)| (k.to_owned(), v.to_owned()))
                .collect(),
            accept_json: true,
        };
        let response = self
            .transport
            .post_form(request, cancel)
            .await
            .map_err(|e| match e {
                OAuthError::RedirectRefused => OAuthClientError::RedirectRefused,
                OAuthError::Cancelled => OAuthClientError::Cancelled,
                OAuthError::ResponseTooLarge => OAuthClientError::ResponseTooLarge,
                _ => OAuthClientError::Transport("request failed".to_owned()),
            })?;
        if (300..400).contains(&response.status) {
            return Err(OAuthClientError::RedirectRefused);
        }
        if response.body.len() > MAX_BODY {
            return Err(OAuthClientError::ResponseTooLarge);
        }
        if !(200..300).contains(&response.status) {
            let value: serde_json::Value =
                serde_json::from_slice(&response.body).unwrap_or_default();
            let error = value.get("error").and_then(|v| v.as_str()).unwrap_or("");
            let subtype = value.get("error_subtype").and_then(|v| v.as_str());
            let reauth = crate::product::is_invalid_rapt(error, subtype.unwrap_or(""));
            // Classify the complete response before constructing a scrubbed, bounded diagnostic excerpt.
            let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
            for secret in &secrets {
                redactor.register_secret(secret.clone());
                redactor.register_secret(noko_oauth::percent_encode_rfc3986(secret));
            }
            let mut whitespace_secrets: Vec<_> = secrets
                .iter()
                .filter(|secret| secret.trim().is_empty())
                .collect();
            whitespace_secrets.sort_by_key(|secret| std::cmp::Reverse(secret.len()));
            let safe = |s: &str| -> String {
                let mut value = redactor.redact_str(s);
                for secret in &whitespace_secrets {
                    value = value.replace(secret.as_str(), "[REDACTED]");
                }
                value.chars().take(500).collect()
            };
            let diagnostic = if value.is_null() {
                safe(&String::from_utf8_lossy(&response.body))
            } else {
                safe(&scrub_json(value.clone(), &safe).to_string())
            };
            let detail = OAuthErrorDetail {
                oauth_error: if reauth {
                    "invalid_grant".to_owned()
                } else {
                    safe(error)
                },
                oauth_error_subtype: if reauth {
                    Some("invalid_rapt".to_owned())
                } else {
                    subtype.map(safe)
                },
                reauthentication_required: reauth,
                automatic_retry: false,
                status: response.status,
                diagnostic,
            };
            return Err(if reauth {
                OAuthClientError::ReauthRequired(detail)
            } else {
                OAuthClientError::ProviderRejected(detail)
            });
        }
        let body: TokenBody = serde_json::from_slice(&response.body)
            .map_err(|_| OAuthClientError::InvalidResponse("invalid token response".to_owned()))?;
        Ok(OAuthTokenResponse {
            access_token: SecretString::new(body.access_token),
            refresh_token: body.refresh_token.map(SecretString::new),
            expires_in: body.expires_in,
            scope: body.scope,
            token_type: body.token_type,
        })
    }
}

fn scrub_json(value: serde_json::Value, scrub: &impl Fn(&str) -> String) -> serde_json::Value {
    match value {
        serde_json::Value::Object(map) => serde_json::Value::Object(
            map.into_iter()
                .map(|(key, value)| {
                    let sensitive = matches!(
                        key.as_str(),
                        "code"
                            | "code_verifier"
                            | "refresh_token"
                            | "client_secret"
                            | "access_token"
                            | "assertion"
                    ) || noko_redact::is_sensitive_key(&key);
                    (
                        key,
                        if sensitive {
                            serde_json::Value::String("[REDACTED]".to_owned())
                        } else {
                            scrub_json(value, scrub)
                        },
                    )
                })
                .collect(),
        ),
        serde_json::Value::Array(items) => {
            serde_json::Value::Array(items.into_iter().map(|v| scrub_json(v, scrub)).collect())
        }
        serde_json::Value::String(s) => serde_json::Value::String(scrub(&s)),
        other => other,
    }
}
