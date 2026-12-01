#![forbid(unsafe_code)]

//! Single-shot access to Calendar v3 read operations.
use bytes::Bytes;
use http::{Method, Request, header};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use serde_json::Value;
use tokio_util::sync::CancellationToken;
use url::Url;

const BASE: &str = "https://www.googleapis.com/calendar/v3/";
const MAX_BODY: u64 = 4 * 1024 * 1024;

#[derive(Debug, thiserror::Error)]
pub enum ReadError {
    #[error("invalid request")]
    Request,
    #[error("calendar request failed")]
    Transport,
    #[error("calendar returned HTTP {0}")]
    Status(u16),
    #[error("invalid calendar response")]
    Response,
}

fn endpoint(segments: &[&str]) -> Result<Url, ReadError> {
    if segments
        .iter()
        .any(|segment| matches!(*segment, "" | "." | ".."))
    {
        return Err(ReadError::Request);
    }
    let mut url = Url::parse(BASE).map_err(|_| ReadError::Request)?;
    url.path_segments_mut()
        .map_err(|_| ReadError::Request)?
        .pop_if_empty()
        .extend(segments);
    Ok(url)
}

/// Reader client. The token is supplied by the caller and is never read from the environment.
pub struct CalendarReader {
    client: HttpxClient,
}

impl Default for CalendarReader {
    fn default() -> Self {
        Self {
            client: HttpxClient::new(ClientOptions {
                redirect: RedirectPolicy::RefuseRedirects,
                ..Default::default()
            }),
        }
    }
}

impl CalendarReader {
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
        serde_json::from_slice(&body).map_err(|_| ReadError::Response)
    }

    pub async fn calendar_list(
        &self,
        token: &str,
        cancel: &CancellationToken,
    ) -> Result<Value, ReadError> {
        self.request(
            Method::GET,
            endpoint(&["users", "me", "calendarList"])?,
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
            endpoint(&["calendars", calendar, "events"])?,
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
            endpoint(&["calendars", calendar, "events", event])?,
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
        let body = serde_json::to_vec(query).map_err(|_| ReadError::Request)?;
        self.request(
            Method::POST,
            endpoint(&["freeBusy"])?,
            token,
            body.into(),
            cancel,
        )
        .await
    }
}

#[cfg(test)]
#[path = "../tests/support/api_contract.rs"]
mod api_contract;

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn identifiers_are_single_encoded_segments() {
        let url = endpoint(&["calendars", "a/b", "events", "x?y"]).unwrap();
        assert_eq!(url.path(), "/calendar/v3/calendars/a%2Fb/events/x%3Fy");
        assert!(endpoint(&["calendars", "..", "events"]).is_err());
    }
}
