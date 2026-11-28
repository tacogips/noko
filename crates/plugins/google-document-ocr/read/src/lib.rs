#![forbid(unsafe_code)]

use std::collections::HashSet;
use std::time::Duration;

use noko_plugin_gocr_core::{OcrCapability, classify};
use serde_json::{Map, Value};

/// Returns false before credentials or network access for any non-reader method.
#[must_use]
pub fn allows(http_method: &str, method_id: &str) -> bool {
    classify(http_method, method_id) == OcrCapability::Reader
}

/// Location of a pagination token in the request.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TokenLocation {
    Query,
    Body,
}

/// Deterministic pagination and polling failures.
#[derive(Debug, PartialEq, Eq)]
pub enum ReadError<E> {
    CapabilityDenied,
    InitialPageToken,
    PageLimit,
    RepeatedPageToken,
    InvalidResponse,
    Deadline,
    OperationNameChanged,
    Request(E),
}

/// Fetch all pages, bounded to 10,000 requests and without accepting an initial token.
pub fn all_pages<E>(
    http_method: &str,
    method_id: &str,
    query: &mut Map<String, Value>,
    body: &mut Map<String, Value>,
    location: TokenLocation,
    max_pages: usize,
    mut fetch: impl FnMut(&Map<String, Value>, &Map<String, Value>) -> Result<Value, E>,
) -> Result<Vec<Value>, ReadError<E>> {
    if !allows(http_method, method_id) {
        return Err(ReadError::CapabilityDenied);
    }
    if query.contains_key("pageToken") || body.contains_key("pageToken") {
        return Err(ReadError::InitialPageToken);
    }
    let max_pages = max_pages.min(10_000);
    if max_pages == 0 {
        return Err(ReadError::PageLimit);
    }
    let mut seen = HashSet::new();
    let mut pages = Vec::new();
    loop {
        let page = fetch(query, body).map_err(ReadError::Request)?;
        let next = match page.get("nextPageToken") {
            None | Some(Value::Null) => "",
            Some(Value::String(token)) => token,
            _ => return Err(ReadError::InvalidResponse),
        };
        let next = next.to_owned();
        pages.push(page);
        if next.is_empty() {
            return Ok(pages);
        }
        if pages.len() >= max_pages {
            return Err(ReadError::PageLimit);
        }
        if !seen.insert(next.clone()) {
            return Err(ReadError::RepeatedPageToken);
        }
        let target = match location {
            TokenLocation::Query => &mut *query,
            TokenLocation::Body => &mut *body,
        };
        target.insert("pageToken".to_owned(), Value::String(next));
    }
}

/// A monotonic clock and sleeper used by the operation poller.
pub trait PollClock {
    fn now(&self) -> Duration;
    fn sleep(&mut self, duration: Duration);
}

/// Poll a named operation until done or the deadline; each request has at most 120 seconds.
pub fn wait_for_operation<E>(
    clock: &mut impl PollClock,
    name: &str,
    deadline: Duration,
    interval: Duration,
    mut fetch: impl FnMut(&str, Duration) -> Result<Value, E>,
) -> Result<Value, ReadError<E>> {
    if interval.is_zero() {
        return Err(ReadError::InvalidResponse);
    }
    loop {
        let now = clock.now();
        if now >= deadline {
            return Err(ReadError::Deadline);
        }
        let timeout = (deadline - now).min(Duration::from_secs(120));
        let operation = fetch(name, timeout).map_err(ReadError::Request)?;
        if operation.get("name").and_then(Value::as_str) != Some(name) {
            return Err(ReadError::OperationNameChanged);
        }
        if operation.get("done").and_then(Value::as_bool) == Some(true) {
            return Ok(operation);
        }
        let now = clock.now();
        if now >= deadline {
            return Err(ReadError::Deadline);
        }
        clock.sleep(interval.min(deadline - now));
    }
}

/// Execute one reader request; callers must also check `allows` before credential loading.
pub async fn execute(
    transport: &noko_plugin_gocr_core::OcrTransport,
    method_id: &str,
    request: http::Request<bytes::Bytes>,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<(http::StatusCode, Vec<u8>), Value> {
    if !allows(request.method().as_str(), method_id) {
        return Err(noko_plugin_gocr_core::error_envelope(
            OcrCapability::Reader,
            false,
            "Capability denied",
        ));
    }
    match transport.execute(request, cancel).await {
        Ok((status, _)) if status.is_server_error() => Err(noko_plugin_gocr_core::error_envelope(
            OcrCapability::Reader,
            true,
            "Server error",
        )),
        Ok(response) => Ok(response),
        Err(_) => Err(noko_plugin_gocr_core::error_envelope(
            OcrCapability::Reader,
            true,
            "Transport error",
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn pagination_enforces_capability_initial_token_and_repeats() {
        let mut query = Map::new();
        let mut body = Map::new();
        let denied = all_pages(
            "DELETE",
            "x",
            &mut query,
            &mut body,
            TokenLocation::Query,
            10,
            |_, _| -> Result<Value, ()> { panic!("must not fetch") },
        );
        assert_eq!(denied, Err(ReadError::CapabilityDenied));
        query.insert("pageToken".into(), json!("initial"));
        let initial = all_pages(
            "GET",
            "x",
            &mut query,
            &mut body,
            TokenLocation::Query,
            10,
            |_, _| -> Result<Value, ()> { panic!("must not fetch") },
        );
        assert_eq!(initial, Err(ReadError::InitialPageToken));
        query.clear();
        let repeated = all_pages(
            "GET",
            "x",
            &mut query,
            &mut body,
            TokenLocation::Body,
            10,
            |_, _| Ok::<_, ()>(json!({"nextPageToken":"same"})),
        );
        assert_eq!(repeated, Err(ReadError::RepeatedPageToken));
        assert_eq!(body.get("pageToken"), Some(&json!("same")));
    }

    #[test]
    fn pagination_bounds_requests() {
        let mut q = Map::new();
        let mut b = Map::new();
        let mut requests = 0;
        let result = all_pages(
            "GET",
            "x",
            &mut q,
            &mut b,
            TokenLocation::Query,
            2,
            |_, _| {
                requests += 1;
                Ok::<_, ()>(json!({"nextPageToken":requests.to_string()}))
            },
        );
        assert_eq!(result, Err(ReadError::PageLimit));
        assert_eq!(requests, 2);
    }

    #[derive(Default)]
    struct Clock(Duration, Vec<Duration>);
    impl PollClock for Clock {
        fn now(&self) -> Duration {
            self.0
        }
        fn sleep(&mut self, duration: Duration) {
            self.0 += duration;
            self.1.push(duration);
        }
    }
    #[test]
    fn polling_obeys_deadline_and_operation_identity() {
        let mut clock = Clock::default();
        let mut timeouts = Vec::new();
        let result = wait_for_operation(
            &mut clock,
            "ops/1",
            Duration::from_secs(3),
            Duration::from_secs(2),
            |_, timeout| {
                timeouts.push(timeout);
                Ok::<_, ()>(json!({"name":"ops/1"}))
            },
        );
        assert_eq!(result, Err(ReadError::Deadline));
        assert_eq!(clock.1, [Duration::from_secs(2), Duration::from_secs(1)]);
        assert_eq!(timeouts, [Duration::from_secs(3), Duration::from_secs(1)]);
        let mut clock = Clock::default();
        let result = wait_for_operation(
            &mut clock,
            "ops/1",
            Duration::from_secs(500),
            Duration::from_secs(1),
            |_, timeout| {
                assert_eq!(timeout, Duration::from_secs(120));
                Ok::<_, ()>(json!({"name":"ops/2", "done":true}))
            },
        );
        assert_eq!(result, Err(ReadError::OperationNameChanged));
    }
}
