//! Scripted HTTP server bound exclusively to an ephemeral IPv4 loopback port.

use std::collections::{BTreeMap, VecDeque};
use std::fs::{File, OpenOptions};
use std::future::Future;
use std::io::{self, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpListener};
use std::path::Path;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use axum::Router;
use axum::body::{Body, Bytes, HttpBody, to_bytes};
use axum::extract::{Request, State};
use axum::http::{HeaderValue, Response, StatusCode, header};
use axum::routing::any;
use hyper::body::Frame;
use serde::Serialize;
use tokio::sync::oneshot;

/// A response in a route's ordered script.
#[derive(Clone, Debug)]
pub struct ScriptedResponse {
    /// HTTP status to return.
    pub status: u16,
    /// Response body bytes, before any truncation fault.
    pub body: Vec<u8>,
    /// Delay before sending response headers.
    pub delay: Duration,
    /// If set, send only this many bytes while advertising the original length.
    pub truncate_at: Option<usize>,
    /// Optional redirect location; the status must be a redirect.
    pub redirect: Option<String>,
}

impl Default for ScriptedResponse {
    fn default() -> Self {
        Self {
            status: 200,
            body: Vec::new(),
            delay: Duration::ZERO,
            truncate_at: None,
            redirect: None,
        }
    }
}

/// Match an exact method and path, consuming responses in order.
#[derive(Clone, Debug)]
pub struct Route {
    pub method: String,
    pub path: String,
    pub responses: Vec<ScriptedResponse>,
}

struct RouteState {
    method: String,
    path: String,
    responses: VecDeque<ScriptedResponse>,
}

struct Shared {
    routes: Mutex<Vec<RouteState>>,
    trace: Mutex<File>,
}

#[derive(Serialize)]
struct Trace<'a> {
    method: &'a str,
    path: &'a str,
    query: Option<&'a str>,
    headers: BTreeMap<String, String>,
    body_digest: String,
}

/// Owned HTTP server; dropping it stops its runtime and joins its thread.
pub struct HttpMock {
    address: SocketAddr,
    shutdown: Option<oneshot::Sender<()>>,
    thread: Option<JoinHandle<()>>,
}

impl HttpMock {
    /// Starts the mock and opens the JSONL trace for appending.
    pub fn start(routes: Vec<Route>, trace_path: impl AsRef<Path>) -> io::Result<Self> {
        let trace = OpenOptions::new()
            .create(true)
            .append(true)
            .open(trace_path)?;
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
        listener.set_nonblocking(true)?;
        let address = listener.local_addr()?;
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()?;
        let routes = routes
            .into_iter()
            .map(|route| RouteState {
                method: route.method,
                path: route.path,
                responses: route.responses.into(),
            })
            .collect();
        let state = Arc::new(Shared {
            routes: Mutex::new(routes),
            trace: Mutex::new(trace),
        });
        let (shutdown, receive) = oneshot::channel();
        let thread = thread::spawn(move || {
            runtime.block_on(async move {
                let Ok(listener) = tokio::net::TcpListener::from_std(listener) else {
                    return;
                };
                let router = Router::new().fallback(any(handle)).with_state(state);
                let _ = axum::serve(listener, router)
                    .with_graceful_shutdown(async {
                        let _ = receive.await;
                    })
                    .await;
            })
        });
        Ok(Self {
            address,
            shutdown: Some(shutdown),
            thread: Some(thread),
        })
    }

    /// Socket address of this mock.
    #[must_use]
    pub fn address(&self) -> SocketAddr {
        self.address
    }
}

impl Drop for HttpMock {
    fn drop(&mut self) {
        if let Some(shutdown) = self.shutdown.take() {
            let _ = shutdown.send(());
        }
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

async fn handle(State(shared): State<Arc<Shared>>, request: Request) -> Response<Body> {
    let (parts, body) = request.into_parts();
    let Ok(body) = to_bytes(body, 16 * 1024 * 1024).await else {
        return response(StatusCode::PAYLOAD_TOO_LARGE, Body::empty());
    };
    let digest = ring::digest::digest(&ring::digest::SHA256, &body);
    let body_digest = digest
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let headers = parts
        .headers
        .keys()
        .map(|key| (key.to_string(), "<redacted>".to_owned()))
        .collect();
    let trace = Trace {
        method: parts.method.as_str(),
        path: parts.uri.path(),
        query: parts.uri.query(),
        headers,
        body_digest,
    };
    let trace_ok = shared.trace.lock().ok().is_some_and(|mut file| {
        serde_json::to_writer(&mut *file, &trace).is_ok() && writeln!(file).is_ok()
    });
    if !trace_ok {
        return response(StatusCode::INTERNAL_SERVER_ERROR, Body::empty());
    }
    let script = shared.routes.lock().ok().and_then(|mut routes| {
        routes
            .iter_mut()
            .find(|route| route.method == parts.method.as_str() && route.path == parts.uri.path())
            .and_then(|route| route.responses.pop_front())
    });
    let Some(script) = script else {
        return response(StatusCode::NOT_FOUND, Body::empty());
    };
    tokio::time::sleep(script.delay).await;
    let Ok(status) = StatusCode::from_u16(script.status) else {
        return response(StatusCode::INTERNAL_SERVER_ERROR, Body::empty());
    };
    let original_len = script.body.len();
    let truncated = script.truncate_at.is_some_and(|limit| limit < original_len);
    let mut bytes = script.body;
    if let Some(limit) = script.truncate_at {
        bytes.truncate(limit);
    }
    let body = if truncated {
        Body::new(TruncatedBody {
            bytes: Some(Bytes::from(bytes)),
            delay: Box::pin(tokio::time::sleep(Duration::from_millis(20))),
        })
    } else {
        Body::from(bytes)
    };
    let mut result = response(status, body);
    if truncated && let Ok(length) = HeaderValue::from_str(&original_len.to_string()) {
        result.headers_mut().insert(header::CONTENT_LENGTH, length);
    }
    if let Some(location) = script.redirect {
        if !status.is_redirection() {
            return response(StatusCode::INTERNAL_SERVER_ERROR, Body::empty());
        }
        let Ok(value) = HeaderValue::from_str(&location) else {
            return response(StatusCode::INTERNAL_SERVER_ERROR, Body::empty());
        };
        result.headers_mut().insert(header::LOCATION, value);
    }
    result
}

fn response(status: StatusCode, body: Body) -> Response<Body> {
    let mut result = Response::new(body);
    *result.status_mut() = status;
    result
}

// The default size hint is deliberately unknown: the advertised content length
// is larger than the bytes emitted, simulating a peer that disconnects early.
struct TruncatedBody {
    bytes: Option<Bytes>,
    delay: Pin<Box<tokio::time::Sleep>>,
}

impl HttpBody for TruncatedBody {
    type Data = Bytes;
    type Error = io::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Self::Data>, Self::Error>>> {
        if let Some(bytes) = self.bytes.take() {
            return Poll::Ready(Some(Ok(Frame::data(bytes))));
        }
        match self.delay.as_mut().poll(cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(()) => Poll::Ready(Some(Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "scripted truncation",
            )))),
        }
    }
}
