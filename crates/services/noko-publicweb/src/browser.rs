//! Offline browser mediation.
mod confined;
use crate::{
    dns::Resolver,
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse, Fetcher, Method},
};
pub use confined::ConfinedBrowserBridge;
use std::{
    future::Future,
    io::{self, Write},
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
    fn fetch<'a>(
        &'a self,
        url: &'a str,
        options: &'a FetchOptions<'a>,
        cancel: &'a CancellationToken,
        budget: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>>;
}
impl<R: Resolver> GuardedFetch for Fetcher<R> {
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

/// Rendering boundary, injectable for offline fixtures. Implementations must only use the mediator.
pub trait BrowserBridge {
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

/// Private, automatically removed staging directory for the embedded bridge.
pub struct StagedBridge {
    dir: PathBuf,
    script: PathBuf,
    cleanup_on_drop: bool,
}
impl StagedBridge {
    #[cfg(unix)]
    pub fn create(parent: &Path) -> io::Result<Self> {
        use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
        use std::sync::atomic::{AtomicU64, Ordering};
        static NEXT: AtomicU64 = AtomicU64::new(0);
        for _ in 0..128 {
            let dir = parent.join(format!(
                "noko-publicweb-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            match std::fs::DirBuilder::new().mode(0o700).create(&dir) {
                Ok(()) => {
                    let script = dir.join("bridge.py");
                    let result = std::fs::OpenOptions::new()
                        .write(true)
                        .create_new(true)
                        .mode(0o400)
                        .open(&script)
                        .and_then(|mut file| file.write_all(BRIDGE_SCRIPT.as_bytes()));
                    if let Err(error) = result {
                        let _ = std::fs::remove_dir_all(&dir);
                        return Err(error);
                    }
                    return Ok(Self {
                        dir,
                        script,
                        cleanup_on_drop: true,
                    });
                }
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(error) => return Err(error),
            }
        }
        Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "could not allocate private bridge directory",
        ))
    }
    #[cfg(not(unix))]
    pub fn create(_parent: &Path) -> io::Result<Self> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "private staging is unavailable",
        ))
    }
    pub fn directory(&self) -> &Path {
        &self.dir
    }
    pub fn script(&self) -> &Path {
        &self.script
    }
}
impl Drop for StagedBridge {
    fn drop(&mut self) {
        if self.cleanup_on_drop {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }
}
