//! Offline browser mediation.
mod confined;
mod hops;
use crate::{
    dns::Resolver,
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse, Fetcher, Method},
};
pub use confined::ConfinedBrowserBridge;
pub use hops::BrowserHopSession;
use std::{
    future::Future,
    io,
    path::{Path, PathBuf},
    pin::Pin,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

pub const MAX_REQUESTS: usize = 100;
pub const MAX_TOTAL_BYTES: usize = 20 * 1024 * 1024;
pub const MAX_RESPONSE_BYTES: usize = 2 * 1024 * 1024;
pub const BRIDGE_SCRIPT: &str = noko_sandbox::BROWSER_BRIDGE_SCRIPT;

/// A browser route request; unrecognized methods and blocked resources fail closed.
pub struct RouteRequest<'a> {
    pub url: &'a str,
    pub method: &'a str,
    pub resource_type: &'a str,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BrowserError {
    Unavailable,
    Blocked,
    Fetch(FetchError),
    Failed,
}

/// Injectable boundary used by deterministic tests; real implementations must use guarded fetching.
pub trait GuardedFetch {
    /// Allow the browser boundary to use a terminal-only synthetic fetch fixture.
    /// Real network fetchers must use guarded hop sessions instead.
    fn terminal_fixture_only(&self) -> bool {
        false
    }

    /// Construct a guarded one-hop chain. Terminal-only fixtures fail closed.
    fn hop_session<'a>(
        &'a self,
        _options: FetchOptions<'a>,
        _cancel: &'a CancellationToken,
    ) -> Result<Box<dyn BrowserHopSession + Send + 'a>, FetchError> {
        Err(FetchError::InvalidOptions)
    }

    fn fetch<'a>(
        &'a self,
        url: &'a str,
        options: &'a FetchOptions<'a>,
        cancel: &'a CancellationToken,
        budget: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>>;
}
impl<R: Resolver> GuardedFetch for Fetcher<R> {
    fn hop_session<'a>(
        &'a self,
        options: FetchOptions<'a>,
        cancel: &'a CancellationToken,
    ) -> Result<Box<dyn BrowserHopSession + Send + 'a>, FetchError> {
        Ok(Box::new(crate::transport::HopSession::new(
            self, &options, cancel,
        )?))
    }

    fn fetch<'a>(
        &'a self,
        url: &'a str,
        options: &'a FetchOptions<'a>,
        cancel: &'a CancellationToken,
        budget: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        Box::pin(self.fetch_budgeted(url, options, cancel, budget))
    }
}

/// Serializes all browser routes through a shared session budget.
pub struct Mediator<'a, F> {
    fetcher: &'a F,
    blocked_hosts: &'a [&'a str],
    allowed_url_pattern: Option<&'a str>,
    deadline: tokio::time::Instant,
    cancel: &'a CancellationToken,
    budget: FetchBudget,
    failed: bool,
    hops: hops::PendingHops<'a>,
}
impl<'a, F: GuardedFetch> Mediator<'a, F> {
    pub fn new(
        fetcher: &'a F,
        blocked_hosts: &'a [&'a str],
        allowed_url_pattern: Option<&'a str>,
        timeout: Duration,
        cancel: &'a CancellationToken,
    ) -> Self {
        Self::with_deadline(
            fetcher,
            blocked_hosts,
            allowed_url_pattern,
            tokio::time::Instant::now() + timeout,
            cancel,
        )
    }

    /// Construct a mediator sharing the caller's absolute execution deadline.
    pub fn with_deadline(
        fetcher: &'a F,
        blocked_hosts: &'a [&'a str],
        allowed_url_pattern: Option<&'a str>,
        deadline: tokio::time::Instant,
        cancel: &'a CancellationToken,
    ) -> Self {
        Self {
            fetcher,
            blocked_hosts,
            allowed_url_pattern,
            deadline,
            cancel,
            budget: FetchBudget {
                requests_remaining: MAX_REQUESTS,
                bytes_remaining: MAX_TOTAL_BYTES,
            },
            failed: false,
            hops: hops::PendingHops::default(),
        }
    }
    pub async fn route(
        &mut self,
        request: RouteRequest<'_>,
    ) -> Result<FetchResponse, BrowserError> {
        if self.failed || matches!(request.resource_type, "image" | "media" | "font") {
            return Err(BrowserError::Blocked);
        }
        let method = match request.method {
            "GET" => Method::Get,
            "HEAD" => Method::Head,
            _ => return Err(BrowserError::Blocked),
        };
        let timeout = self
            .deadline
            .saturating_duration_since(tokio::time::Instant::now());
        if timeout < Duration::from_millis(1) {
            self.failed = true;
            return Err(BrowserError::Failed);
        }
        let options = FetchOptions {
            method,
            timeout,
            body_limit: MAX_RESPONSE_BYTES,
            blocked_hosts: self.blocked_hosts,
            allowed_url_pattern: self.allowed_url_pattern,
            if_none_match: None,
            if_modified_since: None,
        };
        match self
            .fetcher
            .fetch(request.url, &options, self.cancel, &mut self.budget)
            .await
        {
            Ok(mut response) => {
                response.headers.remove(hyper::header::SET_COOKIE);
                Ok(response)
            }
            Err(error) => {
                self.failed = true;
                Err(BrowserError::Fetch(error))
            }
        }
    }
}

/// Bounded browser page data. The URL is the admitted main-frame navigation.
#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BrowserPage {
    pub url: String,
    pub title: String,
    pub text: String,
    pub links: Vec<String>,
    pub published_at: Option<String>,
}

/// Rendering boundary, injectable for offline fixtures. Implementations must only use the mediator.
pub trait BrowserBridge {
    /// Rich projections must be explicitly supported; text alone is not metadata.
    fn render_page<'a, F: GuardedFetch + Sync>(
        &'a self,
        _url: &'a str,
        _wait: Duration,
        _max_text_chars: usize,
        _mediator: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<BrowserPage, BrowserError>> + Send + 'a>> {
        Box::pin(async { Err(BrowserError::Unavailable) })
    }

    fn render<'a, F: GuardedFetch + Sync>(
        &'a self,
        url: &'a str,
        wait: Duration,
        max_text_chars: usize,
        mediator: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<String, BrowserError>> + Send + 'a>>;
}

/// No host process is launched until verified OS confinement provides interactive stdio.
pub struct UnavailableBridge;
impl BrowserBridge for UnavailableBridge {
    fn render<'a, F: GuardedFetch + Sync>(
        &'a self,
        _url: &'a str,
        _wait: Duration,
        _max_text_chars: usize,
        _mediator: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<String, BrowserError>> + Send + 'a>> {
        Box::pin(async { Err(BrowserError::Unavailable) })
    }
}

/// Explicit owner-selected Python executable, preferring the current name over the legacy alias.
pub fn python_executable(
    current: Option<&std::ffi::OsStr>,
    legacy: Option<&std::ffi::OsStr>,
) -> Option<PathBuf> {
    current
        .filter(|s| !s.is_empty())
        .or_else(|| legacy.filter(|s| !s.is_empty()))
        .map(PathBuf::from)
}

/// Private staging for the embedded bridge, automatically removed before launch.
pub struct StagedBridge {
    pinned: noko_sandbox::BrowserStage,
    script: PathBuf,
    cleanup_on_drop: bool,
}
impl StagedBridge {
    pub fn create(parent: &Path) -> io::Result<Self> {
        let pinned = noko_sandbox::BrowserStage::create(parent)?;
        let script = pinned.script();
        Ok(Self {
            pinned,
            script,
            cleanup_on_drop: true,
        })
    }

    pub fn directory(&self) -> &Path {
        self.pinned.directory()
    }

    pub fn script(&self) -> &Path {
        &self.script
    }
}
impl Drop for StagedBridge {
    fn drop(&mut self) {
        if self.cleanup_on_drop {
            let _ = self.pinned.retire();
        }
    }
}
