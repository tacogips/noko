use super::validate::{AnswerViolation, RequestViolation};
use crate::core::AgentError;
#[derive(Debug, thiserror::Error)]
pub enum DecisionsError {
    #[error("invalid request: {0}")]
    InvalidRequest(RequestViolation),
    #[error("bad request")]
    BadRequest,
    #[error("unauthorized")]
    Unauthorized,
    #[error("insufficient credits")]
    InsufficientCredits,
    #[error("forbidden")]
    Forbidden,
    #[error("model or provider not found")]
    NotFound,
    #[error("payload too large")]
    PayloadTooLarge,
    #[error("rate limited")]
    RateLimited,
    #[error("server error")]
    ServerError,
    #[error("upstream error (not billed)")]
    BadGateway,
    #[error("unavailable")]
    Unavailable,
    #[error("timeout")]
    Timeout,
    #[error("overloaded")]
    Overloaded,
    #[error("unexpected status {0}")]
    UnexpectedStatus(u16),
    #[error("invalid response: {0}")]
    Protocol(AnswerViolation),
    #[error("refused")]
    Refused { keys: Vec<String> },
    #[error("cancelled")]
    Cancelled,
    #[error("transport failed")]
    Transport { unknown_outcome: bool },
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RetryClass {
    Retryable,
    Terminal,
}
pub fn retry_class(status: u16) -> RetryClass {
    if matches!(status, 429 | 500 | 502 | 503 | 524 | 529) {
        RetryClass::Retryable
    } else {
        RetryClass::Terminal
    }
}
pub fn status_error(status: u16) -> DecisionsError {
    match status {
        400 => DecisionsError::BadRequest,
        401 => DecisionsError::Unauthorized,
        402 => DecisionsError::InsufficientCredits,
        403 => DecisionsError::Forbidden,
        404 => DecisionsError::NotFound,
        413 => DecisionsError::PayloadTooLarge,
        429 => DecisionsError::RateLimited,
        500 => DecisionsError::ServerError,
        502 => DecisionsError::BadGateway,
        503 => DecisionsError::Unavailable,
        524 => DecisionsError::Timeout,
        529 => DecisionsError::Overloaded,
        _ => DecisionsError::UnexpectedStatus(status),
    }
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ErrorEnvelope {
    pub code: i64,
    pub message: String,
}

// Provider messages may contain credentials other than the configured secret.
fn redact_key_like_tokens(message: &str) -> String {
    fn token_char(c: char) -> bool {
        c.is_ascii_alphanumeric() || "-._~+/=".contains(c)
    }
    let mut output = String::with_capacity(message.len());
    let mut rest = message;
    while !rest.is_empty() {
        let bearer = rest
            .get(..7)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case("bearer "));
        if bearer {
            output.push_str(&rest[..7]);
            rest = &rest[7..];
        }
        if bearer || rest.starts_with("sk-or-") {
            let end = rest.find(|c: char| !token_char(c)).unwrap_or(rest.len());
            if end > 0 {
                output.push_str("[REDACTED]");
                rest = &rest[end..];
                continue;
            }
        }
        if let Some(c) = rest.chars().next() {
            output.push(c);
            rest = &rest[c.len_utf8()..];
        }
    }
    output
}

pub fn parse_error_envelope(body: &[u8], credential: &str) -> Option<ErrorEnvelope> {
    let value: serde_json::Value = serde_json::from_slice(body).ok()?;
    let e = value.get("error")?;
    let mut redact = noko_redact::Redactor::with_min_secret_len(1);
    if !credential.is_empty() {
        redact.register_secret(credential.to_owned());
    }
    Some(ErrorEnvelope {
        code: e.get("code")?.as_i64()?,
        message: redact
            .scrub_response(&redact_key_like_tokens(e.get("message")?.as_str()?))
            .unwrap_or_default()
            .chars()
            .take(256)
            .collect(),
    })
}
impl From<DecisionsError> for AgentError {
    fn from(e: DecisionsError) -> Self {
        match e {
            DecisionsError::InvalidRequest(v) => AgentError::InvalidParams(v.to_string()),
            DecisionsError::Protocol(v) => AgentError::Protocol {
                code: -32031,
                message: v.to_string(),
            },
            DecisionsError::Refused { .. } => AgentError::Protocol {
                code: -32031,
                message: "request refused".into(),
            },
            DecisionsError::Cancelled => AgentError::Cancelled,
            DecisionsError::Transport { unknown_outcome } => AgentError::Transport {
                code: -32010,
                message: "decisions transport failed".into(),
                unknown_outcome,
            },
            other => AgentError::Transport {
                code: -32010,
                message: other.to_string(),
                unknown_outcome: false,
            },
        }
    }
}
