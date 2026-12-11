//! Read-only SPA asset serving through pinned filesystem capabilities.
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

use async_graphql::async_trait::async_trait;
use axum::{body::Body, response::Response};
use bytes::Bytes;
use http::{HeaderValue, StatusCode, header};
use noko_fsafe::{FsafeError, Root};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use tokio_util::task::AbortOnDropHandle;

use crate::{AdditionalRequest, AdditionalRoutes, RequestMethod, Route};

const MAX_ASSET_BYTES: u64 = 64 * 1024 * 1024;
const ASSET_SLOTS: usize = 4;

/// Ordered locations supplied by the host, independent of process-global state.
#[derive(Default)]
pub struct AssetLocations {
    pub explicit: Option<PathBuf>,
    pub bundle: Option<PathBuf>,
    pub executable_dir: Option<PathBuf>,
    pub working_dir: Option<PathBuf>,
}

impl AssetLocations {
    fn candidates(&self) -> Vec<PathBuf> {
        let mut paths = Vec::new();
        if let Some(path) = &self.explicit {
            paths.push(path.clone());
        }
        if let Some(path) = &self.bundle {
            paths.push(path.join("Web"));
        }
        if let Some(dir) = &self.executable_dir {
            if let Some(parent) = dir.parent() {
                paths.push(parent.join("Resources/Web"));
            }
            paths.push(dir.join("Web"));
            if let Some(parent) = dir.parent() {
                paths.push(parent.join("share/noko/web"));
                paths.push(parent.join("share/riela/web"));
            }
        }
        if let Some(dir) = &self.working_dir {
            paths.push(dir.join("web/dist"));
        }
        paths
    }
}

/// Static route handler; unhandled requests are passed to its successor.
pub struct AssetRoutes {
    root: Option<Arc<Root>>,
    successor: Option<Arc<dyn AdditionalRoutes>>,
    slots: Arc<Semaphore>,
    csrf_token: Option<zeroize::Zeroizing<Vec<u8>>>,
}
impl AssetRoutes {
    /// Select the first available directory, rejecting symlink components.
    #[must_use]
    pub fn new(locations: &AssetLocations, successor: Option<Arc<dyn AdditionalRoutes>>) -> Self {
        let root = locations
            .candidates()
            .iter()
            .find_map(|path| Root::open(path, true, None).ok())
            .map(Arc::new);
        Self {
            root,
            successor,
            slots: Arc::new(Semaphore::new(ASSET_SLOTS)),
            csrf_token: None,
        }
    }

    /// Add the same-origin browser bootstrap token to the served index.
    #[must_use]
    pub fn with_csrf_token(mut self, token: Vec<u8>) -> Self {
        self.csrf_token = Some(zeroize::Zeroizing::new(token));
        self
    }

    async fn serve(&self, request: &AdditionalRequest<'_>) -> Response {
        if !matches!(
            request.admission.method,
            RequestMethod::Get | RequestMethod::Head
        ) {
            return response(StatusCode::METHOD_NOT_ALLOWED, Body::empty());
        }
        let components = &request.admission.components;
        if components
            .iter()
            .any(|s| !noko_fsafe::valid_component(s.as_bytes()))
            || components.first().is_some_and(|s| {
                matches!(
                    s.as_str(),
                    "api" | "graphql" | "healthz" | "overview" | "distributed" | "note"
                )
            })
        {
            return response(StatusCode::NOT_FOUND, Body::empty());
        }
        let Some(root) = &self.root else {
            return response(StatusCode::SERVICE_UNAVAILABLE, Body::empty());
        };
        if request.cancelled.is_cancelled() {
            return response(StatusCode::SERVICE_UNAVAILABLE, Body::empty());
        }
        let Ok(permit) = Arc::clone(&self.slots).try_acquire_owned() else {
            return response(StatusCode::SERVICE_UNAVAILABLE, Body::empty());
        };
        let requested = if components.is_empty() {
            "index.html".to_owned()
        } else {
            components.join("/")
        };
        let root = Arc::clone(root);
        let head = request.admission.method == RequestMethod::Head;
        let inject = self.csrf_token.is_some();
        let work = AbortOnDropHandle::new(tokio::task::spawn_blocking(move || {
            let asset = find_asset(&root, requested, head && !inject)?;
            Some((asset, permit))
        }));
        let asset = tokio::select! {
            biased;
            () = request.cancelled.cancelled() => {
                return response(StatusCode::SERVICE_UNAVAILABLE, Body::empty());
            }
            asset = work => asset,
        };
        let ((name, asset), permit) = match asset {
            Ok(Some(asset)) => asset,
            Ok(None) => return response(StatusCode::NOT_FOUND, Body::empty()),
            Err(_) => return response(StatusCode::SERVICE_UNAVAILABLE, Body::empty()),
        };
        let asset = match (asset, self.csrf_token.as_ref()) {
            (Asset::Content(mut bytes), Some(token)) if name == "index.html" => {
                let mut meta =
                    zeroize::Zeroizing::new(b"<meta name=\"noko-csrf\" content=\"".to_vec());
                meta.extend_from_slice(token);
                meta.extend_from_slice(b"\">\n");
                let position = csrf_insertion_position(&bytes);
                bytes.splice(position..position, meta.iter().copied());
                Asset::Content(bytes)
            }
            (asset, _) => asset,
        };
        let (length, body) = match asset {
            Asset::Metadata(length) => (length, Body::empty()),
            Asset::Content(mut bytes) => {
                let length = bytes.len() as u64;
                let body = if head {
                    use zeroize::Zeroize;
                    bytes.zeroize();
                    Body::empty()
                } else {
                    Body::from(Bytes::from_owner(AssetBuffer {
                        bytes,
                        _permit: permit,
                    }))
                };
                (length, body)
            }
        };
        let mut result = response(StatusCode::OK, body);
        result
            .headers_mut()
            .insert(header::CONTENT_TYPE, HeaderValue::from_static(mime(&name)));
        if let Ok(value) = HeaderValue::from_str(&length.to_string()) {
            result.headers_mut().insert(header::CONTENT_LENGTH, value);
        }
        let cache = if name == "index.html" {
            Some(if self.csrf_token.is_some() {
                "no-store"
            } else {
                "no-cache"
            })
        } else if hashed(&name)
            && !Path::new(&name)
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("html"))
        {
            Some("public, max-age=31536000, immutable")
        } else {
            None
        };
        if let Some(cache) = cache {
            result
                .headers_mut()
                .insert(header::CACHE_CONTROL, HeaderValue::from_static(cache));
        }
        result
    }
}

#[async_trait]
impl AdditionalRoutes for AssetRoutes {
    async fn handle(&self, request: AdditionalRequest<'_>) -> Option<Response> {
        if request.admission.route == Route::Static {
            Some(self.serve(&request).await)
        } else if let Some(next) = &self.successor {
            next.handle(request).await
        } else {
            None
        }
    }
}

enum Asset {
    Metadata(u64),
    Content(Vec<u8>),
}

struct AssetBuffer {
    bytes: Vec<u8>,
    // A slow response continues to count against resident asset capacity.
    _permit: OwnedSemaphorePermit,
}

impl Drop for AssetBuffer {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        self.bytes.zeroize();
    }
}

impl AsRef<[u8]> for AssetBuffer {
    fn as_ref(&self) -> &[u8] {
        &self.bytes
    }
}

fn csrf_insertion_position(bytes: &[u8]) -> usize {
    if let Some(start) = bytes
        .windows(5)
        .position(|part| part.eq_ignore_ascii_case(b"<head"))
    {
        let suffix = &bytes[start + 5..];
        if suffix
            .first()
            .is_some_and(|byte| *byte == b'>' || byte.is_ascii_whitespace())
            && let Some(end) = suffix.iter().position(|byte| *byte == b'>')
        {
            return start + 5 + end + 1;
        }
    }
    if let Some(end) = bytes
        .windows(7)
        .position(|part| part.eq_ignore_ascii_case(b"</head>"))
    {
        return end;
    }
    if let Some(start) = bytes
        .windows(9)
        .position(|part| part.eq_ignore_ascii_case(b"<!doctype"))
        && let Some(end) = bytes[start..].iter().position(|byte| *byte == b'>')
    {
        return start + end + 1;
    }
    0
}

fn find_asset(root: &Root, requested: String, head: bool) -> Option<(String, Asset)> {
    let load = |name| {
        if head {
            root.regular_file_len(name, MAX_ASSET_BYTES)
                .map(Asset::Metadata)
        } else {
            root.read_file(name, MAX_ASSET_BYTES).map(Asset::Content)
        }
    };
    match load(&requested) {
        Ok(asset) => Some((requested, asset)),
        Err(FsafeError::Io { source, .. })
            if source.kind() == std::io::ErrorKind::NotFound
                && Path::new(&requested).extension().is_none() =>
        {
            Some(("index.html".to_owned(), load("index.html").ok()?))
        }
        Err(_) => None,
    }
}

fn response(status: StatusCode, body: Body) -> Response {
    let mut response = Response::new(body);
    *response.status_mut() = status;
    response
}
fn hashed(name: &str) -> bool {
    let Some(file) = Path::new(name).file_name().and_then(|f| f.to_str()) else {
        return false;
    };
    file.split(['.', '-'])
        .any(|part| part.len() >= 8 && part.bytes().all(|b| b.is_ascii_hexdigit()))
}
fn mime(name: &str) -> &'static str {
    match Path::new(name)
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase()
        .as_str()
    {
        "html" => "text/html; charset=utf-8",
        "js" | "mjs" => "text/javascript; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "json" | "map" => "application/json",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "ico" => "image/x-icon",
        "woff" => "font/woff",
        "woff2" => "font/woff2",
        "ttf" => "font/ttf",
        "wasm" => "application/wasm",
        "txt" => "text/plain; charset=utf-8",
        _ => "application/octet-stream",
    }
}

#[cfg(all(test, unix))]
mod tests {
    use std::{
        sync::{Mutex, mpsc},
        time::Duration,
    };

    use http::HeaderMap;
    use noko_fsafe::{FaultHooks, FaultPoint};
    use tokio::{sync::oneshot, time::timeout};
    use tokio_util::sync::CancellationToken;

    use super::*;
    use crate::AdmittedRequest;

    const WAIT: Duration = Duration::from_secs(4);

    struct HoldFirstOpen {
        started: Mutex<Option<oneshot::Sender<()>>>,
        release: Mutex<mpsc::Receiver<()>>,
    }

    impl FaultHooks for HoldFirstOpen {
        fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
            if point == FaultPoint::BeforeLeafOpen {
                let started = self.started.lock().unwrap().take();
                if let Some(started) = started {
                    started.send(()).unwrap();
                    self.release.lock().unwrap().recv_timeout(WAIT).unwrap();
                }
            }
            Ok(())
        }
    }

    #[tokio::test]
    async fn cancelled_request_releases_async_wait_but_bounds_running_io_and_response_bytes() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().canonicalize().unwrap();
        std::fs::write(path.join("index.html"), b"index").unwrap();
        let (starting, started) = oneshot::channel();
        let (release, released) = mpsc::channel();
        let root = Root::open(
            &path,
            true,
            Some(Arc::new(HoldFirstOpen {
                started: Mutex::new(Some(starting)),
                release: Mutex::new(released),
            })),
        )
        .unwrap();
        let routes = AssetRoutes {
            root: Some(Arc::new(root)),
            successor: None,
            slots: Arc::new(Semaphore::new(1)),
            csrf_token: None,
        };
        let headers = HeaderMap::new();
        let request = |cancelled| AdditionalRequest {
            admission: AdmittedRequest {
                method: RequestMethod::Get,
                route: Route::Static,
                components: vec![],
                body_limit: 0,
                browser: false,
                bearer: None,
            },
            headers: &headers,
            body: Bytes::new(),
            peer: "127.0.0.1:12".parse().unwrap(),
            cancelled,
        };
        let cancelled = CancellationToken::new();
        let first = routes.handle(request(cancelled.clone()));
        tokio::pin!(first);
        timeout(WAIT, async {
            tokio::select! {
                signal = started => signal.unwrap(),
                _ = &mut first => panic!("response completed before the file opened"),
            }
        })
        .await
        .unwrap();
        cancelled.cancel();
        let stopped = timeout(WAIT, &mut first).await.unwrap().unwrap();
        assert_eq!(stopped.status(), StatusCode::SERVICE_UNAVAILABLE);
        let saturated = routes
            .handle(request(CancellationToken::new()))
            .await
            .unwrap();
        assert_eq!(saturated.status(), StatusCode::SERVICE_UNAVAILABLE);
        release.send(()).unwrap();
        drop(
            timeout(WAIT, routes.slots.acquire())
                .await
                .unwrap()
                .unwrap(),
        );

        let loaded = routes
            .handle(request(CancellationToken::new()))
            .await
            .unwrap();
        assert_eq!(loaded.status(), StatusCode::OK);
        let saturated = routes
            .handle(request(CancellationToken::new()))
            .await
            .unwrap();
        assert_eq!(saturated.status(), StatusCode::SERVICE_UNAVAILABLE);
        drop(loaded);
        let recovered = routes
            .handle(request(CancellationToken::new()))
            .await
            .unwrap();
        assert_eq!(recovered.status(), StatusCode::OK);
    }
}
