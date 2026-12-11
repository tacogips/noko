#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

mod collect;
pub mod transport;
pub use collect::{Collected, collect};

/// Transport stage at which a GET failed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Stage {
    Dns,
    Connect,
    Tls,
    RequestWriting,
    ResponseReading,
    Other,
}

/// Transport failure cause.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Cause {
    Timeout,
    Offline,
    ConnectionRefused,
    Reset,
    Other,
}

/// Whether the GET failure is retryable before the attempt budget is exhausted.
#[must_use]
pub fn retryable(stage: Stage, cause: Cause) -> bool {
    matches!(cause, Cause::Timeout | Cause::Offline)
        || (stage == Stage::Connect && cause == Cause::ConnectionRefused)
        || (matches!(stage, Stage::RequestWriting | Stage::ResponseReading)
            && cause == Cause::Reset)
}

/// Whether an HTTP status is retryable for GET requests.
#[must_use]
pub fn retryable_status(status: u16) -> bool {
    status == 429 || (500..=599).contains(&status)
}

/// Maximum physical GET attempts.
pub const MAX_ATTEMPTS: usize = 3;

/// Validate a pagination URL against the configured HTTPS origin and API version.
pub fn cursor_from_next(next: &str, host: &str, version: &str) -> Result<url::Url, &'static str> {
    let url = url::Url::parse(next).map_err(|_| "invalid pagination URL")?;
    let prefix = format!("/{version}/");
    if url.scheme() != "https"
        || url.host_str() != Some(host)
        || url.port().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
        || !(url.path() == format!("/{version}") || url.path().starts_with(&prefix))
    {
        return Err("pagination URL outside pinned origin or version");
    }
    Ok(url)
}

/// Track bounded pagination consumption.
#[derive(Debug, Clone, Copy)]
pub struct CollectionBudget {
    pub max_pages: usize,
    pub max_items: usize,
    pub max_bytes: usize,
    pages: usize,
    items: usize,
    bytes: usize,
}
impl CollectionBudget {
    #[must_use]
    pub fn new(max_pages: usize, max_items: usize, max_bytes: usize) -> Self {
        Self {
            max_pages,
            max_items,
            max_bytes,
            pages: 0,
            items: 0,
            bytes: 0,
        }
    }
    /// Consume a page only when each bound remains satisfied.
    pub fn consume(&mut self, items: usize, bytes: usize) -> Result<(), &'static str> {
        let pages = self.pages.checked_add(1).ok_or("page budget exceeded")?;
        let items = self
            .items
            .checked_add(items)
            .ok_or("item budget exceeded")?;
        let bytes = self
            .bytes
            .checked_add(bytes)
            .ok_or("byte budget exceeded")?;
        if pages > self.max_pages || items > self.max_items || bytes > self.max_bytes {
            return Err("collection budget exceeded");
        }
        self.pages = pages;
        self.items = items;
        self.bytes = bytes;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pagination_is_origin_and_version_pinned() {
        assert!(
            cursor_from_next(
                "https://graph.example/v21.0/123?after=abc",
                "graph.example",
                "v21.0"
            )
            .is_ok()
        );
        assert!(
            cursor_from_next("https://other.example/v21.0/123", "graph.example", "v21.0").is_err()
        );
        assert!(
            cursor_from_next("https://graph.example/v20.0/123", "graph.example", "v21.0").is_err()
        );
        assert!(
            cursor_from_next("http://graph.example/v21.0/123", "graph.example", "v21.0").is_err()
        );
        assert!(
            cursor_from_next(
                "https://graph.example/v21.0/123#x",
                "graph.example",
                "v21.0"
            )
            .is_err()
        );
    }

    #[test]
    fn page_budget_cannot_be_exceeded_or_partially_consumed() {
        let mut budget = CollectionBudget::new(2, 3, 10);
        assert!(budget.consume(2, 5).is_ok());
        assert!(budget.consume(2, 1).is_err());
        assert!(budget.consume(1, 5).is_ok());
        assert!(budget.consume(0, 0).is_err());
    }

    #[test]
    fn retry_priority_handles_overlaps() {
        for stage in [
            Stage::Dns,
            Stage::Tls,
            Stage::Connect,
            Stage::RequestWriting,
            Stage::ResponseReading,
            Stage::Other,
        ] {
            assert!(retryable(stage, Cause::Timeout));
            assert!(retryable(stage, Cause::Offline));
        }
        assert!(retryable(Stage::Connect, Cause::ConnectionRefused));
        assert!(retryable(Stage::ResponseReading, Cause::Reset));
        assert!(!retryable(Stage::Dns, Cause::Reset));
        assert!(!retryable(Stage::Tls, Cause::Other));
        assert!(retryable_status(429));
        assert!(retryable_status(503));
        assert!(!retryable_status(400));
    }
}
