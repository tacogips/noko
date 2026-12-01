#![forbid(unsafe_code)]

//! Calendar event mutations. Ambiguous transport failures are never replayed.
use bytes::Bytes;
use http::{Method, Request, header};
use noko_httpx::{
    ClientOptions, HttpDoer, HttpxClient, HttpxError, RedirectPolicy, RetryAfterAbove,
    parse_retry_after, read_body,
};
use serde_json::Value;
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use url::Url;

#[derive(Debug, thiserror::Error)]
pub enum WriteError {
    #[error("invalid request")]
    Request,
    #[error("mutation outcome unknown")]
    OutcomeUnknown,
    #[error("calendar returned HTTP {0}")]
    Status(u16),
    #[error("invalid calendar response")]
    Response,
}

fn endpoint(calendar: &str, event: Option<&str>) -> Result<Url, WriteError> {
    if calendar.is_empty()
        || matches!(calendar, "." | "..")
        || event.is_some_and(|id| id.is_empty() || matches!(id, "." | ".."))
    {
        return Err(WriteError::Request);
    }
    let mut url =
        Url::parse("https://www.googleapis.com/calendar/v3/").map_err(|_| WriteError::Request)?;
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

fn rate_limited(body: &[u8]) -> bool {
    if body.len() > 65_536 {
        return false;
    }
    let Ok(value) = serde_json::from_slice::<Value>(body) else {
        return false;
    };
    let Some(errors) = value.pointer("/error/errors").and_then(Value::as_array) else {
        return false;
    };
    (1..=16).contains(&errors.len())
        && errors.iter().all(|item| {
            matches!(
                item.get("reason").and_then(Value::as_str),
                Some("rateLimitExceeded" | "userRateLimitExceeded")
            )
        })
}

pub struct CalendarWriter {
    client: HttpxClient,
    max_retries: u8,
    #[cfg(test)]
    test_origin: Option<Url>,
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
            #[cfg(test)]
            test_origin: None,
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
        #[cfg(test)]
        let url = if let Some(origin) = &self.test_origin {
            assert_eq!(origin.scheme(), "http");
            assert!(
                origin
                    .host_str()
                    .and_then(|host| host.parse::<std::net::IpAddr>().ok())
                    .is_some_and(|ip| ip.is_loopback())
            );
            let mut local = origin.clone();
            local.set_path(url.path());
            local.set_query(url.query());
            local
        } else {
            url
        };
        for attempt in 0..=self.max_retries {
            let request = Request::builder()
                .method(method.clone())
                .uri(url.as_str())
                .header(header::AUTHORIZATION, format!("Bearer {token}"))
                .header(header::CONTENT_TYPE, "application/json")
                .body(body.clone())
                .map_err(|_| WriteError::Request)?;
            let response = self
                .client
                .execute(request, cancel)
                .await
                .map_err(|_| WriteError::OutcomeUnknown)?;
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
                return if data.is_empty() {
                    Ok(Value::Null)
                } else {
                    serde_json::from_slice(&data).map_err(|_| WriteError::Response)
                };
            }
            if status.is_server_error() {
                return Err(WriteError::OutcomeUnknown);
            }
            if attempt < self.max_retries
                && (status.as_u16() == 429 || (status.as_u16() == 403 && rate_limited(&data)))
                && let Some(delay) = delay
            {
                tokio::select! { _ = cancel.cancelled() => return Err(WriteError::Status(status.as_u16())), () = tokio::time::sleep(delay) => {} }
                continue;
            }
            return Err(WriteError::Status(status.as_u16()));
        }
        Err(WriteError::OutcomeUnknown)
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
        let body = serde_json::to_vec(&event).map_err(|_| WriteError::Request)?;
        self.mutate(
            Method::POST,
            endpoint(calendar, None)?,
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
        let body = serde_json::to_vec(event).map_err(|_| WriteError::Request)?;
        self.mutate(
            Method::PATCH,
            endpoint(calendar, Some(id))?,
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
            endpoint(calendar, Some(id))?,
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
    fn validates_ids_and_rate_limits() {
        assert!(endpoint("..", None).is_err());
        assert!(
            endpoint("x", Some("a/b"))
                .unwrap()
                .path()
                .ends_with("a%2Fb")
        );
        assert!(rate_limited(
            br#"{"error":{"errors":[{"reason":"rateLimitExceeded"}]}}"#
        ));
        assert!(!rate_limited(br#"{"error":{"errors":[]}}"#));
        assert!(!rate_limited(&vec![0; 65_537]));
    }
}
