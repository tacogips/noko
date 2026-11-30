use crate::{
    browser::*,
    reader::{self, PublicWebRequest, ReaderError, ReaderMode},
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse},
};
use std::{
    future::Future,
    pin::Pin,
    sync::atomic::{AtomicUsize, Ordering},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

struct Fake {
    calls: AtomicUsize,
    body: &'static [u8],
    fail: bool,
}
impl GuardedFetch for Fake {
    fn fetch<'a>(
        &'a self,
        _url: &'a str,
        opts: &'a FetchOptions<'a>,
        _cancel: &'a CancellationToken,
        budget: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            assert_eq!(opts.allowed_url_pattern, Some("https://safe.*"));
            assert_eq!(opts.blocked_hosts, &["blocked.example"]);
            if budget.requests_remaining == 0 || budget.bytes_remaining < self.body.len() {
                return Err(FetchError::BudgetExceeded);
            }
            budget.requests_remaining -= 1;
            budget.bytes_remaining -= self.body.len();
            if self.fail {
                return Err(FetchError::Connect);
            }
            let mut headers = hyper::HeaderMap::new();
            headers.insert(hyper::header::SET_COOKIE, "secret=value".parse().unwrap());
            Ok(FetchResponse {
                status: 200,
                url: "https://safe.example/".into(),
                headers,
                body: self.body.to_vec(),
            })
        })
    }
}
struct Fixture;
impl BrowserBridge for Fixture {
    fn render<'a, F: GuardedFetch + Sync>(
        &'a self,
        url: &'a str,
        wait: Duration,
        max: usize,
        mediator: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<String, BrowserError>> + Send + 'a>> {
        Box::pin(async move {
            assert_eq!(wait, Duration::from_millis(1500));
            assert_eq!(max, 20_000);
            let response = mediator
                .route(RouteRequest {
                    url,
                    method: "GET",
                    resource_type: "document",
                })
                .await?;
            assert!(!response.headers.contains_key(hyper::header::SET_COOKIE));
            Ok("rendered".into())
        })
    }
}
fn request() -> PublicWebRequest {
    let mut req = PublicWebRequest::new("https://safe.example/".parse().unwrap());
    req.allowed_url_pattern = Some("https://safe.*".into());
    req.blocked_hosts = vec!["blocked.example".into()];
    req
}
#[tokio::test]
async fn auto_http_and_browser_modes() {
    let fetcher = Fake {
        calls: AtomicUsize::new(0),
        body: b"<html><body>short</body></html>",
        fail: false,
    };
    let cancel = CancellationToken::new();
    let mut req = request();
    assert_eq!(
        reader::read(&fetcher, &Fixture, &req, &cancel)
            .await
            .unwrap()
            .text,
        "rendered"
    );
    assert_eq!(fetcher.calls.load(Ordering::SeqCst), 2);
    req.mode = ReaderMode::Http;
    assert_eq!(
        reader::read(&fetcher, &Fixture, &req, &cancel)
            .await
            .unwrap()
            .text,
        "short"
    );
    req.mode = ReaderMode::Browser;
    assert_eq!(
        reader::read(&fetcher, &UnavailableBridge, &req, &cancel).await,
        Err(ReaderError::Browser(BrowserError::Unavailable))
    );
}
#[tokio::test]
async fn mediator_blocks_unsafe_requests_and_poisoned_session() {
    let fetcher = Fake {
        calls: AtomicUsize::new(0),
        body: b"x",
        fail: true,
    };
    let cancel = CancellationToken::new();
    let mut mediator = Mediator::new(
        &fetcher,
        &["blocked.example"],
        Some("https://safe.*"),
        Duration::from_secs(20),
        &cancel,
    );
    for (method, resource_type) in [
        ("POST", "document"),
        ("GET", "image"),
        ("GET", "font"),
        ("GET", "media"),
    ] {
        assert!(matches!(
            mediator
                .route(RouteRequest {
                    url: "https://safe.example",
                    method,
                    resource_type
                })
                .await,
            Err(BrowserError::Blocked)
        ));
    }
    assert_eq!(fetcher.calls.load(Ordering::SeqCst), 0);
    assert!(matches!(
        mediator
            .route(RouteRequest {
                url: "https://safe.example",
                method: "HEAD",
                resource_type: "document"
            })
            .await,
        Err(BrowserError::Fetch(FetchError::Connect))
    ));
    assert!(matches!(
        mediator
            .route(RouteRequest {
                url: "https://safe.example",
                method: "GET",
                resource_type: "document"
            })
            .await,
        Err(BrowserError::Blocked)
    ));
    assert_eq!(fetcher.calls.load(Ordering::SeqCst), 1);
}
#[tokio::test]
async fn mediator_enforces_request_budget() {
    let fetcher = Fake {
        calls: AtomicUsize::new(0),
        body: b"x",
        fail: false,
    };
    let cancel = CancellationToken::new();
    let mut mediator = Mediator::new(
        &fetcher,
        &["blocked.example"],
        Some("https://safe.*"),
        Duration::from_secs(20),
        &cancel,
    );
    for _ in 0..100 {
        assert!(
            mediator
                .route(RouteRequest {
                    url: "https://safe.example",
                    method: "GET",
                    resource_type: "script"
                })
                .await
                .is_ok()
        );
    }
    assert!(matches!(
        mediator
            .route(RouteRequest {
                url: "https://safe.example",
                method: "GET",
                resource_type: "script"
            })
            .await,
        Err(BrowserError::Fetch(FetchError::BudgetExceeded))
    ));
}
#[cfg(unix)]
#[test]
fn staging_has_private_modes_and_cleanup() {
    use std::os::unix::fs::PermissionsExt;
    let stage = StagedBridge::create(&std::env::temp_dir()).unwrap();
    let file = stage.script().to_owned();
    let dir = file.parent().unwrap().to_owned();
    assert_eq!(
        std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        std::fs::metadata(&file).unwrap().permissions().mode() & 0o777,
        0o400
    );
    drop(stage);
    assert!(!dir.exists());
}
