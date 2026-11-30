//! Typed OTLP exporters over an explicitly trusted HTTP transport.
use crate::Config;
use bytes::Bytes;
use http::{Request, Response, Uri, header::CONTENT_TYPE};
use noko_httpx::{HttpDoer, read_body};
use opentelemetry_http::{HttpClient, HttpError};
use opentelemetry_otlp::{
    LogExporter, MetricExporter, Protocol, SpanExporter, WithExportConfig, WithHttpConfig,
};
use std::{future::Future, pin::Pin, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;
use url::Url;

const TIMEOUT: Duration = Duration::from_secs(10);
const RESPONSE_LIMIT: u64 = 64 * 1024;

/// Typed exporters; provider construction and record production are owned by the caller.
pub struct Exporters {
    /// OTLP log exporter. Directly exported records must have an observed timestamp;
    /// the SDK's log conversion requires it.
    pub logs: LogExporter,
    /// OTLP span exporter.
    pub traces: SpanExporter,
    /// OTLP metric exporter.
    pub metrics: MetricExporter,
}

#[derive(Clone)]
struct Transport {
    doer: Arc<dyn HttpDoer>,
    endpoint: Uri,
}
impl std::fmt::Debug for Transport {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("OtlpTransport")
    }
}
fn failure() -> HttpError {
    std::io::Error::other("telemetry export failed").into()
}
impl HttpClient for Transport {
    fn send_bytes<'a, 'async_trait>(
        &'a self,
        request: Request<Bytes>,
    ) -> Pin<Box<dyn Future<Output = Result<Response<Bytes>, HttpError>> + Send + 'async_trait>>
    where
        'a: 'async_trait,
        Self: 'async_trait,
    {
        Box::pin(async move {
            // Never forward ambient SDK headers or an SDK-resolved destination.
            if request
                .headers()
                .contains_key(http::header::CONTENT_ENCODING)
            {
                return Err(failure());
            }
            let mut outbound = Request::post(self.endpoint.clone())
                .body(request.into_body())
                .map_err(|_| failure())?;
            outbound.headers_mut().insert(
                CONTENT_TYPE,
                http::HeaderValue::from_static("application/json"),
            );
            let cancel = CancellationToken::new();
            let _cancel_on_drop = cancel.clone().drop_guard();
            let response = tokio::time::timeout(TIMEOUT, async {
                let response = self
                    .doer
                    .execute(outbound, &cancel)
                    .await
                    .map_err(|_| failure())?;
                let status = response.status();
                read_body(response, RESPONSE_LIMIT)
                    .await
                    .map_err(|_| failure())?;
                Response::builder()
                    .status(status)
                    .body(Bytes::new())
                    .map_err(|_| failure())
            })
            .await;
            cancel.cancel();
            response.map_err(|_| failure())?
        })
    }
}

fn endpoints(endpoint: &str) -> Result<[Uri; 3], &'static str> {
    let authority = endpoint
        .split_once("://")
        .map(|(_, tail)| tail.split(['/', '?', '#']).next().unwrap_or(""));
    if authority.is_none_or(|part| part.contains('@')) {
        return Err("invalid telemetry endpoint");
    }
    let mut url = Url::parse(endpoint).map_err(|_| "invalid telemetry endpoint")?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || url.port() == Some(0)
        || url.query().is_some()
        || url.fragment().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err("invalid telemetry endpoint");
    }
    let base = url.path().trim_end_matches('/').to_owned();
    let mut build = |signal: &str| {
        url.set_path(&format!("{base}/v1/{signal}"));
        url.as_str()
            .parse::<Uri>()
            .map_err(|_| "invalid telemetry endpoint")
    };
    Ok([build("logs")?, build("traces")?, build("metrics")?])
}

/// Construct typed exporters from injected configuration without exporting records.
///
/// The injected transport is trusted: it must refuse redirects and must not attach
/// ambient credentials. `HttpxClient` configured with `RedirectPolicy::RefuseRedirects`
/// and no client credentials satisfies this requirement. Propagation headers are not
/// implicitly trusted or forwarded by this adapter.
pub fn build_exporters(
    config: &Config,
    doer: Arc<dyn HttpDoer>,
) -> Result<Option<Exporters>, &'static str> {
    if config.disabled {
        return Ok(None);
    }
    let Some(endpoint) = config.endpoint.as_deref() else {
        return Ok(None);
    };
    let [logs_uri, traces_uri, metrics_uri] = endpoints(endpoint)?;
    let transport = |endpoint: Uri| Transport {
        doer: Arc::clone(&doer),
        endpoint,
    };
    let logs = LogExporter::builder()
        .with_http()
        .with_protocol(Protocol::HttpJson)
        .with_endpoint(logs_uri.to_string())
        .with_timeout(TIMEOUT)
        .with_http_client(transport(logs_uri))
        .build()
        .map_err(|_| "telemetry exporter configuration failed")?;
    let traces = SpanExporter::builder()
        .with_http()
        .with_protocol(Protocol::HttpJson)
        .with_endpoint(traces_uri.to_string())
        .with_timeout(TIMEOUT)
        .with_http_client(transport(traces_uri))
        .build()
        .map_err(|_| "telemetry exporter configuration failed")?;
    let metrics = MetricExporter::builder()
        .with_http()
        .with_protocol(Protocol::HttpJson)
        .with_endpoint(metrics_uri.to_string())
        .with_timeout(TIMEOUT)
        .with_http_client(transport(metrics_uri))
        .build()
        .map_err(|_| "telemetry exporter configuration failed")?;
    Ok(Some(Exporters {
        logs,
        traces,
        metrics,
    }))
}
