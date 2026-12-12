#![forbid(unsafe_code)]

//! Calendar event mutations. Ambiguous transport failures are never replayed.

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks;
use bytes::Bytes;
use http::{Method, Request, header};
use noko_httpx::DispatchTracker;
use noko_httpx::{
    ClientOptions, HttpDoer, HttpxClient, HttpxError, RedirectPolicy, RetryAfterAbove,
    parse_retry_after, read_body,
};
use noko_plugin_gcal_core::{
    CalendarMode, Cause, RetryDecision, authorize_raw, cal_write_retry, cal_write_retry_failure,
    raw_endpoint, validate_pinned_base,
};
use serde_json::Value;
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use url::Url;

#[derive(Debug, thiserror::Error)]
pub enum WriteError {
    #[error("invalid request")]
    Request,
    #[error("calendar provider failure before dispatch")]
    Provider,
    #[error("mutation outcome unknown")]
    OutcomeUnknown,
    #[error("calendar returned HTTP {0}")]
    Status(u16),
    #[error("invalid calendar response")]
    Response,
    #[error(transparent)]
    Redaction(#[from] noko_redact::RedactionFailure),
}

fn endpoint(base: &Url, calendar: &str, event: Option<&str>) -> Result<Url, WriteError> {
    if calendar.is_empty()
        || matches!(calendar, "." | "..")
        || event.is_some_and(|id| id.is_empty() || matches!(id, "." | ".."))
    {
        return Err(WriteError::Request);
    }
    let mut url = base.clone();
    {
        let mut path = url.path_segments_mut().map_err(|_| WriteError::Request)?;
        path.pop_if_empty()
            .extend(["calendars", calendar, "events"]);
        if let Some(id) = event {
            path.push(id);
        }
    }
    Ok(url)
}

fn io_cause(error: &(dyn std::error::Error + 'static)) -> Cause {
    use std::io::ErrorKind;
    match error
        .downcast_ref::<std::io::Error>()
        .map(std::io::Error::kind)
    {
        Some(ErrorKind::ConnectionRefused) => Cause::ConnectionRefused,
        Some(ErrorKind::NetworkUnreachable) => Cause::NetworkUnreachable,
        Some(ErrorKind::TimedOut) => Cause::Timeout,
        Some(ErrorKind::Interrupted) => Cause::Canceled,
        Some(ErrorKind::ConnectionReset | ErrorKind::ConnectionAborted) => Cause::Reset,
        _ => Cause::Other,
    }
}

pub struct CalendarWriter {
    client: HttpxClient,
    max_retries: u8,
    base: Url,
}

impl CalendarWriter {
    pub fn new(max_retries: u8) -> Result<Self, WriteError> {
        if max_retries > 5 {
            return Err(WriteError::Request);
        }
        Ok(Self {
            client: HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                ..Default::default()
            }),
            max_retries,
            base: Url::parse("https://www.googleapis.com/calendar/v3/")
                .expect("valid Calendar API base"),
        })
    }

    /// Create a writer with an explicit API base URL.
    pub fn with_base_url(max_retries: u8, base: &str) -> Result<Self, WriteError> {
        let base = validate_pinned_base(base).ok_or(WriteError::Request)?;
        Ok(Self {
            base,
            ..Self::new(max_retries)?
        })
    }

    /// Create a client for a literal loopback test server.
    #[doc(hidden)]
    pub fn with_loopback_base_url(max_retries: u8, base: &str) -> Result<Self, WriteError> {
        let base =
            noko_plugin_gcal_core::validate_loopback_base(base).ok_or(WriteError::Request)?;
        Ok(Self {
            base,
            ..Self::new(max_retries)?
        })
    }

    async fn mutate(
        &self,
        method: Method,
        url: Url,
        token: &str,
        body: Bytes,
        cancel: &CancellationToken,
    ) -> Result<Value, WriteError> {
        for attempt in 0..=self.max_retries {
            let request = Request::builder()
                .method(method.clone())
                .uri(url.as_str())
                .header(header::AUTHORIZATION, format!("Bearer {token}"))
                .header(header::CONTENT_TYPE, "application/json")
                .body(body.clone())
                .map_err(|_| WriteError::Request)?;
            let response = match self.client.execute(request, cancel).await {
                Ok(response) => response,
                Err(HttpxError::Transport { failure, source }) => {
                    match cal_write_retry_failure(
                        &failure,
                        io_cause(source.as_ref()),
                        (attempt, self.max_retries),
                    ) {
                        RetryDecision::Retry => continue,
                        RetryDecision::OutcomeUnknown => return Err(WriteError::OutcomeUnknown),
                        RetryDecision::ProviderError => return Err(WriteError::Provider),
                        _ => return Err(WriteError::Request),
                    }
                }
                Err(HttpxError::SsrfBlocked { .. }) => return Err(WriteError::Request),
                Err(HttpxError::RedirectRefused { .. }) => return Err(WriteError::Response),
                Err(HttpxError::Cancelled) => return Err(WriteError::OutcomeUnknown),
                Err(_) => return Err(WriteError::OutcomeUnknown),
            };
            let status = response.status();
            let delay = if response.headers().contains_key(header::RETRY_AFTER) {
                parse_retry_after(
                    response.headers(),
                    chrono::Utc::now(),
                    Duration::from_secs(60),
                    RetryAfterAbove::RejectAbove,
                )
            } else {
                Some(Duration::ZERO)
            };
            let data = tokio::select! {
                biased;
                () = cancel.cancelled() => return Err(WriteError::OutcomeUnknown),
                data = read_body(response, 65_536) => data.map_err(|error| {
                    if status.is_server_error() || matches!(error, HttpxError::Body(_)) {
                        WriteError::OutcomeUnknown
                    } else {
                        WriteError::Response
                    }
                })?,
            };
            if status.is_success() {
                let input = if data.is_empty() {
                    "null"
                } else {
                    std::str::from_utf8(&data).map_err(|_| WriteError::Response)?
                };
                serde_json::from_str::<Value>(input).map_err(|_| WriteError::Response)?;
                let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
                redactor.register_exact_secret(token);
                let clean = redactor.scrub_json_response(input)?;
                return serde_json::from_str(&clean).map_err(|_| WriteError::Response);
            }
            let decision = cal_write_retry(
                &DispatchTracker::default(),
                Some(status.as_u16()),
                None,
                Cause::Other,
                &data,
                Some(delay.map_or(61, |d| d.as_secs())),
                (attempt, self.max_retries),
            );
            if decision == RetryDecision::OutcomeUnknown {
                return Err(WriteError::OutcomeUnknown);
            }
            if decision == RetryDecision::Retry
                && let Some(delay) = delay
            {
                tokio::select! { _ = cancel.cancelled() => return Err(WriteError::Status(status.as_u16())), () = tokio::time::sleep(delay) => {} }
                continue;
            }
            return Err(WriteError::Status(status.as_u16()));
        }
        Err(WriteError::OutcomeUnknown)
    }

    /// Execute a raw API call using the writer authorization policy.
    pub async fn raw_api(
        &self,
        method: &str,
        path: &str,
        access: &str,
        body: Option<&Value>,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<Value, WriteError> {
        if !authorize_raw(CalendarMode::Writer, method, access) {
            return Err(WriteError::Request);
        }
        let method = Method::from_bytes(method.as_bytes()).map_err(|_| WriteError::Request)?;
        let url = raw_endpoint(&self.base, path).ok_or(WriteError::Request)?;
        let body = body
            .map(|value| {
                let mut value = value.clone();
                value.sort_all_objects();
                serde_json::to_vec(&value)
            })
            .transpose()
            .map_err(|_| WriteError::Request)?
            .unwrap_or_default();
        self.mutate(method, url, token, body.into(), cancel).await
    }

    pub async fn create(
        &self,
        calendar: &str,
        event: &Value,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<Value, WriteError> {
        let mut event = event.clone();
        if let Some(request) = event
            .pointer_mut("/conferenceData/createRequest")
            .and_then(Value::as_object_mut)
        {
            request.insert(
                "requestId".into(),
                Value::String(uuid::Uuid::new_v4().to_string()),
            );
        }
        event.sort_all_objects();
        let body = serde_json::to_vec(&event).map_err(|_| WriteError::Request)?;
        self.mutate(
            Method::POST,
            endpoint(&self.base, calendar, None)?,
            token,
            body.into(),
            cancel,
        )
        .await
    }

    pub async fn update(
        &self,
        calendar: &str,
        id: &str,
        event: &Value,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<Value, WriteError> {
        let mut event = event.clone();
        event.sort_all_objects();
        let body = serde_json::to_vec(&event).map_err(|_| WriteError::Request)?;
        self.mutate(
            Method::PATCH,
            endpoint(&self.base, calendar, Some(id))?,
            token,
            body.into(),
            cancel,
        )
        .await
    }

    pub async fn delete(
        &self,
        calendar: &str,
        id: &str,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<Value, WriteError> {
        self.mutate(
            Method::DELETE,
            endpoint(&self.base, calendar, Some(id))?,
            token,
            Bytes::new(),
            cancel,
        )
        .await
    }
}

#[cfg(test)]
mod wire_tests;

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn maps_io_error_kinds_to_causes() {
        use std::io::{Error, ErrorKind};
        for (kind, cause) in [
            (ErrorKind::ConnectionRefused, Cause::ConnectionRefused),
            (ErrorKind::NetworkUnreachable, Cause::NetworkUnreachable),
            (ErrorKind::TimedOut, Cause::Timeout),
            (ErrorKind::Interrupted, Cause::Canceled),
            (ErrorKind::ConnectionReset, Cause::Reset),
            (ErrorKind::ConnectionAborted, Cause::Reset),
            (ErrorKind::Other, Cause::Other),
        ] {
            assert_eq!(io_cause(&Error::from(kind)), cause);
        }
    }

    #[test]
    fn validates_ids_and_rate_limits() {
        assert!(
            endpoint(
                &Url::parse("https://www.googleapis.com/calendar/v3/").unwrap(),
                "..",
                None
            )
            .is_err()
        );
        assert!(
            endpoint(
                &Url::parse("https://www.googleapis.com/calendar/v3/").unwrap(),
                "x",
                Some("a/b")
            )
            .unwrap()
            .path()
            .ends_with("a%2Fb")
        );
    }
}

#[cfg(test)]
mod json_order_tests {
    use super::*;
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};
    #[tokio::test]
    async fn update_sorts_nested_wire_bytes() {
        let server = MockServer::start().await;
        Mock::given(method("PATCH"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({})))
            .mount(&server)
            .await;
        let writer =
            CalendarWriter::with_loopback_base_url(0, &format!("{}/calendar/v3/", server.uri()))
                .unwrap();
        let event = serde_json::json!({"z":[{"z":1,"a":2}],"a":3});
        writer
            .update(
                "calendar",
                "event",
                &event,
                "synthetic-token",
                &CancellationToken::new(),
            )
            .await
            .unwrap();
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests[0].body, br#"{"a":3,"z":[{"a":2,"z":1}]}"#);
    }
}
