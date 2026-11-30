use super::{AdapterError, FetchResponse, STANDARD, Value, json, output_len};
use base64::Engine as _;
use noko_publicweb::{
    dns::ResolveError,
    parser::ParseError,
    transport::FetchError,
    url::{AdmissionError, parse_destination},
};
use serde_json::Map;
use std::borrow::Cow;

const RESPONSE_OUTPUT_BYTES: usize = 7_000_000;

#[derive(Debug, Clone, Copy)]
pub(super) enum Failure {
    UrlPolicy,
    Blocked,
    Budget,
    Deadline,
    Http(u16),
    Invalid,
    Transport,
    Cancelled,
}

impl Failure {
    fn reason(self) -> Cow<'static, str> {
        match self {
            Self::UrlPolicy => "url-policy".into(),
            Self::Blocked => "blocked-destination".into(),
            Self::Budget => "response-budget".into(),
            Self::Deadline => "deadline".into(),
            Self::Http(status) => format!("http-{status}").into(),
            Self::Invalid => "invalid-input-or-document".into(),
            Self::Transport => "transport-or-browser".into(),
            Self::Cancelled => "cancelled".into(),
        }
    }

    pub(super) fn error(self) -> AdapterError {
        if matches!(self, Self::Cancelled) {
            return AdapterError("plugin invocation cancelled".into());
        }
        AdapterError(format!("public-web failed: {}", self.reason()))
    }

    pub(super) fn status(status: u16) -> Self {
        if (100..=599).contains(&status) {
            Self::Http(status)
        } else {
            Self::Transport
        }
    }

    pub(super) fn can_render(self) -> bool {
        matches!(self, Self::Http(_) | Self::Transport | Self::Budget)
    }
}

impl From<AdmissionError> for Failure {
    fn from(error: AdmissionError) -> Self {
        match error {
            AdmissionError::NonPublicAddress | AdmissionError::BlockedHost => Self::Blocked,
            AdmissionError::InvalidUrl | AdmissionError::InvalidBlockedHosts => Self::Invalid,
        }
    }
}

impl From<ParseError> for Failure {
    fn from(error: ParseError) -> Self {
        match error {
            ParseError::TooLarge => Self::Budget,
            ParseError::InvalidMarkup | ParseError::InvalidFeed => Self::Invalid,
        }
    }
}

impl From<FetchError> for Failure {
    fn from(error: FetchError) -> Self {
        match error {
            FetchError::PatternMismatch => Self::UrlPolicy,
            FetchError::Resolve(ResolveError::Admission(error)) => error.into(),
            FetchError::Resolve(ResolveError::BlockedDestination) | FetchError::PeerMismatch => {
                Self::Blocked
            }
            FetchError::BudgetExceeded | FetchError::HeadersTooLarge | FetchError::BodyTooLarge => {
                Self::Budget
            }
            FetchError::Deadline | FetchError::Resolve(ResolveError::Deadline) => Self::Deadline,
            FetchError::Cancelled | FetchError::Resolve(ResolveError::Cancelled) => Self::Cancelled,
            FetchError::Status(status) => Self::status(status),
            FetchError::InvalidOptions
            | FetchError::InvalidPattern
            | FetchError::InvalidRedirect
            | FetchError::TooManyRedirects => Self::Invalid,
            FetchError::Resolve(ResolveError::Lookup)
            | FetchError::Connect
            | FetchError::Tls
            | FetchError::Http => Self::Transport,
        }
    }
}

#[derive(Clone, Copy)]
pub(super) enum FailureMode {
    Throw,
    Result,
}

impl FailureMode {
    pub(super) fn project(self, result: Result<Value, Failure>) -> Result<Value, AdapterError> {
        match (self, result) {
            (_, Ok(response)) => Ok(response),
            (_, Err(error @ Failure::Cancelled)) | (Self::Throw, Err(error)) => Err(error.error()),
            (Self::Result, Err(error)) => Ok(json!({"ok": false, "failure": error.reason()})),
        }
    }
}

pub(super) fn response_payload(
    response: FetchResponse,
    failure_mode: FailureMode,
    blocked: &[&str],
) -> Result<Value, Failure> {
    let not_modified = match response.status {
        200 => false,
        304 => true,
        status => return Err(Failure::status(status)),
    };
    let url = parse_destination(&response.url, blocked).map_err(Failure::from)?;
    let mut headers = Map::new();
    for (name, value) in &response.headers {
        if !matches!(
            name.as_str(),
            "set-cookie" | "set-cookie2" | "cookie" | "authorization" | "proxy-authorization"
        ) && let Ok(value) = value.to_str()
        {
            headers.insert(name.as_str().to_owned(), Value::String(value.to_owned()));
        }
    }
    let body = if not_modified {
        &[]
    } else {
        response.body.as_slice()
    };
    let mut output = json!({
        "url": url.as_str(),
        "status": response.status,
        "headers": headers,
        "bodyBase64": STANDARD.encode(body),
        "notModified": not_modified,
    });
    if let FailureMode::Result = failure_mode {
        output["ok"] = Value::Bool(true);
    }
    if output_len(&output).map_err(|_| Failure::Budget)? > RESPONSE_OUTPUT_BYTES {
        return Err(Failure::Budget);
    }
    Ok(output)
}
