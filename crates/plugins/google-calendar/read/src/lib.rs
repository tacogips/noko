#![forbid(unsafe_code)]

//! Single-shot access to Calendar v3 read operations.
use bytes::Bytes;
use http::{Method, Request, header};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use noko_plugin_gcal_core::{
    CalendarMode, authorize_raw, raw_endpoint, root_field, validate_free_busy, validate_pinned_base,
};
use serde_json::Value;
use tokio_util::sync::CancellationToken;
use url::Url;

const BASE: &str = "https://www.googleapis.com/calendar/v3/";
const MAX_BODY: u64 = 4 * 1024 * 1024;

#[derive(Debug, thiserror::Error)]
pub enum ReadError {
    #[error("WRITE_DISABLED")]
    WriteDisabled,
    #[error("invalid request")]
    Request,
    #[error("calendar request failed")]
    Transport,
    #[error("calendar returned HTTP {0}")]
    Status(u16),
    #[error("invalid calendar response")]
    Response,
    #[error(transparent)]
    Redaction(#[from] noko_redact::RedactionFailure),
}

fn endpoint(base: &Url, segments: &[&str]) -> Result<Url, ReadError> {
    if segments
        .iter()
        .any(|segment| matches!(*segment, "" | "." | ".."))
    {
        return Err(ReadError::Request);
    }
    let mut url = base.clone();
    url.path_segments_mut()
        .map_err(|_| ReadError::Request)?
        .pop_if_empty()
        .extend(segments);
    Ok(url)
}

fn scrub_provider_response<'a>(
    body: &[u8],
    secrets: impl IntoIterator<Item = &'a str>,
) -> Result<Value, ReadError> {
    let input = std::str::from_utf8(body).map_err(|_| ReadError::Response)?;
    serde_json::from_str::<Value>(input).map_err(|_| ReadError::Response)?;
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    for secret in secrets {
        redactor.register_exact_secret(secret);
    }
    let clean = redactor.scrub_json_response(input)?;
    serde_json::from_str(&clean).map_err(|_| ReadError::Response)
}

/// Reader client. The token is supplied by the caller and is never read from the environment.
pub struct CalendarReader {
    client: HttpxClient,
    base: Url,
}

impl Default for CalendarReader {
    fn default() -> Self {
        Self {
            base: Url::parse(BASE).expect("valid Calendar API base"),
            client: HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                ..Default::default()
            }),
        }
    }
}

impl CalendarReader {
    /// Create a reader with an explicit API base URL.
    pub fn with_base_url(base: &str) -> Result<Self, ReadError> {
        let base = validate_pinned_base(base).ok_or(ReadError::Request)?;
        Ok(Self {
            base,
            ..Self::default()
        })
    }

    /// Create a client for a literal loopback test server.
    #[doc(hidden)]
    pub fn with_loopback_base_url(base: &str) -> Result<Self, ReadError> {
        let base = noko_plugin_gcal_core::validate_loopback_base(base).ok_or(ReadError::Request)?;
        Ok(Self {
            base,
            ..Self::default()
        })
    }

    async fn request(
        &self,
        method: Method,
        url: Url,
        token: &str,
        body: Bytes,
        cancel: &CancellationToken,
    ) -> Result<Value, ReadError> {
        let request = Request::builder()
            .method(method)
            .uri(url.as_str())
            .header(header::AUTHORIZATION, format!("Bearer {token}"))
            .header(header::CONTENT_TYPE, "application/json")
            .body(body)
            .map_err(|_| ReadError::Request)?;
        let response = self
            .client
            .execute(request, cancel)
            .await
            .map_err(|_| ReadError::Transport)?;
        let status = response.status();
        if !status.is_success() {
            return Err(ReadError::Status(status.as_u16()));
        }
        let body = tokio::select! {
            biased;
            () = cancel.cancelled() => return Err(ReadError::Transport),
            body = read_body(response, MAX_BODY) => body.map_err(|_| ReadError::Response)?,
        };
        scrub_provider_response(&body, [token])
    }

    pub async fn calendar_list(
        &self,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<Value, ReadError> {
        self.request(
            Method::GET,
            endpoint(&self.base, &["users", "me", "calendarList"])?,
            token,
            Bytes::new(),
            cancel,
        )
        .await
    }

    pub async fn events(
        &self,
        calendar: &str,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<Value, ReadError> {
        self.request(
            Method::GET,
            endpoint(&self.base, &["calendars", calendar, "events"])?,
            token,
            Bytes::new(),
            cancel,
        )
        .await
    }

    pub async fn event(
        &self,
        calendar: &str,
        event: &str,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<Value, ReadError> {
        self.request(
            Method::GET,
            endpoint(&self.base, &["calendars", calendar, "events", event])?,
            token,
            Bytes::new(),
            cancel,
        )
        .await
    }

    /// The typed freeBusy operation is a read action even though the API uses POST.
    pub async fn free_busy(
        &self,
        query: &Value,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<Value, ReadError> {
        if !validate_free_busy(query) {
            return Err(ReadError::Request);
        }
        let mut query = query.clone();
        query.sort_all_objects();
        let body = serde_json::to_vec(&query).map_err(|_| ReadError::Request)?;
        self.request(
            Method::POST,
            endpoint(&self.base, &["freeBusy"])?,
            token,
            body.into(),
            cancel,
        )
        .await
    }
    /// Execute a raw read request after method-first authorization.
    pub async fn raw_api(
        &self,
        method: &str,
        path: &str,
        access: &str,
        body: Option<&Value>,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<Value, ReadError> {
        if !authorize_raw(CalendarMode::Reader, method, access) {
            return Err(ReadError::WriteDisabled);
        }
        let method = Method::from_bytes(method.as_bytes()).map_err(|_| ReadError::Request)?;
        let url = raw_endpoint(&self.base, path).ok_or(ReadError::Request)?;
        let body = body
            .map(|value| {
                let mut value = value.clone();
                value.sort_all_objects();
                serde_json::to_vec(&value)
            })
            .transpose()
            .map_err(|_| ReadError::Request)?
            .unwrap_or_default();
        self.request(method, url, token, body.into(), cancel).await
    }

    /// Dispatch an inspected single-root query using explicitly supplied arguments.
    /// Dispatch the root operation using JSON arguments. Inline arguments are
    /// rejected. Selection sets are inspected for safety but do not project the
    /// response: the complete provider response is returned.
    pub async fn graphql(
        &self,
        query: &str,
        args: &Value,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<Value, ReadError> {
        let root = root_field(query).map_err(|_| ReadError::Request)?;
        let arg = |name: &str| {
            args.get(name)
                .and_then(Value::as_str)
                .ok_or(ReadError::Request)
        };
        match root {
            "calendarList" | "calendars" => self.calendar_list(token, cancel).await,
            "events" => self.events(arg("calendar")?, token, cancel).await,
            "event" => {
                self.event(arg("calendar")?, arg("id")?, token, cancel)
                    .await
            }
            "freeBusy" => {
                self.free_busy(args.get("input").unwrap_or(args), token, cancel)
                    .await
            }
            _ => Err(ReadError::Request),
        }
    }
}

#[cfg(test)]
#[path = "../tests/support/api_contract.rs"]
mod api_contract;

#[cfg(test)]
mod tests {
    use super::*;
    proptest::proptest! {
        #[test]
        fn generated_provider_response_overlap_repetition_and_scalars(part in "[qxyz]{2,8}") {
            let secret = format!("q{part}q");
            let overlapping = format!("{part}qz");
            let input = serde_json::json!({"value": format!("prefix:{secret}z{secret}{secret}:{overlapping}:suffix")}).to_string();
            let output = scrub_provider_response(input.as_bytes(), [secret.as_str(), overlapping.as_str()]).expect("safe response").to_string();
            proptest::prop_assert!(!output.contains(&secret));
            proptest::prop_assert!(!output.contains(&overlapping));
            for scalar in ["null", "0", "1"] {
                let input = serde_json::json!({"value": format!("prefix:{scalar}{scalar}:suffix")}).to_string();
                let output = scrub_provider_response(input.as_bytes(), [scalar]).expect("safe scalar string").to_string();
                proptest::prop_assert!(!output.contains(scalar));
            }
            let failure = scrub_provider_response(br#"{"value":"REDACTED"}"#, ["REDACTED"]);
            proptest::prop_assert!(failure.is_err());
        }
    }
    proptest::proptest! {
        #[test]
        fn repeated_adjacent_tokens_do_not_reappear(token in "[a-z]{4,12}") {
            let input = serde_json::json!({"value": format!("prefix {token}{token} {token} suffix")}).to_string();
            let output = scrub_provider_response(input.as_bytes(), [token.as_str()]).unwrap().to_string();
            proptest::prop_assert!(!output.contains(&token));
            proptest::prop_assert!(output.contains("[REDACTED]"));
        }
    }

    #[tokio::test]
    async fn graphql_rejects_inline_arguments_even_when_json_disagrees() {
        let reader = CalendarReader::default();
        let query = "query { events(calendar: \"a\") { id } }";
        for args in [serde_json::json!({"calendar": "b"}), serde_json::json!({})] {
            assert!(matches!(
                reader
                    .graphql(query, &args, "synthetic", &CancellationToken::new())
                    .await,
                Err(ReadError::Request)
            ));
        }
    }
    #[test]
    fn identifiers_are_single_encoded_segments() {
        let url = endpoint(
            &Url::parse(BASE).unwrap(),
            &["calendars", "a/b", "events", "x?y"],
        )
        .unwrap();
        assert_eq!(url.path(), "/calendar/v3/calendars/a%2Fb/events/x%3Fy");
        assert!(endpoint(&Url::parse(BASE).unwrap(), &["calendars", "..", "events"]).is_err());
    }
}

#[cfg(test)]
mod json_order_tests {
    use super::*;
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};
    #[tokio::test]
    async fn free_busy_sorts_nested_wire_bytes() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({})))
            .mount(&server)
            .await;
        let reader =
            CalendarReader::with_loopback_base_url(&format!("{}/calendar/v3/", server.uri()))
                .unwrap();
        let query = serde_json::json!({"timeMin":"2026-01-01T00:00:00Z","timeMax":"2026-01-02T00:00:00Z","items":[{"z":1,"id":"test","a":2}]});
        reader
            .free_busy(&query, "synthetic-token", &CancellationToken::new())
            .await
            .unwrap();
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests[0].body, br#"{"items":[{"a":2,"id":"test","z":1}],"timeMax":"2026-01-02T00:00:00Z","timeMin":"2026-01-01T00:00:00Z"}"#);
    }
}
