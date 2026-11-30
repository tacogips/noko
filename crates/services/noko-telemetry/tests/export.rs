use std::{
    sync::{Arc, Weak},
    time::{Duration, SystemTime},
};

use noko_httpx::{ClientOptions, HttpxClient, RedirectPolicy};
use noko_telemetry::{Config, EnvMap, ServiceScope, export::build_exporters};
use opentelemetry::{
    InstrumentationScope,
    logs::{LogRecord, Logger, LoggerProvider},
    metrics::MeterProvider,
    trace::{SpanContext, SpanId, SpanKind, Status, TraceFlags, TraceId, TraceState},
};
use opentelemetry_sdk::{
    Resource,
    error::OTelSdkResult,
    logs::{LogBatch, LogExporter, SdkLoggerProvider},
    metrics::{
        InstrumentKind, ManualReader, Pipeline, SdkMeterProvider, Temporality,
        data::ResourceMetrics, exporter::PushMetricExporter, reader::MetricReader,
    },
    trace::{SpanData, SpanEvents, SpanExporter, SpanLinks},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

fn transport() -> Arc<HttpxClient> {
    Arc::new(HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        ..Default::default()
    }))
}
fn config(endpoint: Option<String>) -> Config {
    let mut c = Config::from_env(&EnvMap::new(), ServiceScope::Cli).unwrap();
    c.endpoint = endpoint;
    c
}

#[derive(Debug, Clone, Default)]
struct SharedReader(Arc<ManualReader>);
impl MetricReader for SharedReader {
    fn register_pipeline(&self, pipeline: Weak<Pipeline>) {
        self.0.register_pipeline(pipeline);
    }
    fn collect(&self, metrics: &mut ResourceMetrics) -> OTelSdkResult {
        self.0.collect(metrics)
    }
    fn force_flush(&self) -> OTelSdkResult {
        self.0.force_flush()
    }
    fn shutdown_with_timeout(&self, timeout: Duration) -> OTelSdkResult {
        self.0.shutdown_with_timeout(timeout)
    }
    fn temporality(&self, kind: InstrumentKind) -> Temporality {
        self.0.temporality(kind)
    }
}

async fn receive(listener: TcpListener, count: usize) -> Vec<(String, serde_json::Value)> {
    let mut captured = Vec::new();
    for _ in 0..count {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut raw = Vec::new();
        let header_end = loop {
            let mut buf = [0; 4096];
            let n = stream.read(&mut buf).await.unwrap();
            assert!(n > 0);
            raw.extend_from_slice(&buf[..n]);
            if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                break pos + 4;
            }
        };
        let headers = std::str::from_utf8(&raw[..header_end]).unwrap();
        let path = headers
            .lines()
            .next()
            .unwrap()
            .split_whitespace()
            .nth(1)
            .unwrap()
            .to_owned();
        assert!(
            headers
                .to_ascii_lowercase()
                .contains("content-type: application/json")
        );
        let length: usize = headers
            .lines()
            .find_map(|line| {
                let (key, value) = line.split_once(':')?;
                key.eq_ignore_ascii_case("content-length")
                    .then(|| value.trim().parse().unwrap())
            })
            .unwrap();
        while raw.len() - header_end < length {
            let mut buf = [0; 4096];
            let n = stream.read(&mut buf).await.unwrap();
            assert!(n > 0);
            raw.extend_from_slice(&buf[..n]);
        }
        let json = serde_json::from_slice(&raw[header_end..header_end + length]).unwrap();
        captured.push((path, json));
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            .await
            .unwrap();
    }
    captured
}

#[tokio::test]
async fn real_sdk_exports_populated_json_for_each_signal() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!("http://{}/collector", listener.local_addr().unwrap());
    let collector = tokio::spawn(receive(listener, 3));
    let exporters = build_exporters(&config(Some(endpoint)), transport())
        .unwrap()
        .unwrap();
    let scope = InstrumentationScope::builder("test-scope").build();
    let provider = SdkLoggerProvider::builder()
        .with_resource(Resource::builder_empty().build())
        .build();
    let logger = provider.logger("test-scope");
    let mut log = logger.create_log_record();
    log.set_body("test-log".into());
    log.set_observed_timestamp(SystemTime::UNIX_EPOCH);
    exporters
        .logs
        .export(LogBatch::new(&[(&log, &scope)]))
        .await
        .unwrap();
    let span = SpanData {
        span_context: SpanContext::new(
            TraceId::from(1),
            SpanId::from(2),
            TraceFlags::SAMPLED,
            false,
            TraceState::default(),
        ),
        parent_span_id: SpanId::INVALID,
        parent_span_is_remote: false,
        span_kind: SpanKind::Internal,
        name: "test-span".into(),
        start_time: SystemTime::UNIX_EPOCH,
        end_time: SystemTime::UNIX_EPOCH + Duration::from_secs(1),
        attributes: vec![],
        dropped_attributes_count: 0,
        events: SpanEvents::default(),
        links: SpanLinks::default(),
        status: Status::Unset,
        instrumentation_scope: scope,
    };
    exporters.traces.export(vec![span]).await.unwrap();
    let reader = SharedReader::default();
    let provider = SdkMeterProvider::builder()
        .with_reader(reader.clone())
        .with_resource(Resource::builder_empty().build())
        .build();
    provider
        .meter("test-scope")
        .u64_counter("test-counter")
        .build()
        .add(7, &[]);
    let mut metrics = ResourceMetrics::default();
    reader.collect(&mut metrics).unwrap();
    exporters.metrics.export(&metrics).await.unwrap();
    let captured = tokio::time::timeout(Duration::from_secs(5), collector)
        .await
        .unwrap()
        .unwrap();
    for (index, (path, json)) in captured.iter().enumerate() {
        let (signal, root, needle) = [
            ("logs", "resourceLogs", "test-log"),
            ("traces", "resourceSpans", "test-span"),
            ("metrics", "resourceMetrics", "test-counter"),
        ][index];
        assert_eq!(path, &format!("/collector/v1/{signal}"));
        assert!(json[root].is_array(), "missing {root}: {json}");
        assert!(json.to_string().contains(needle), "missing data: {json}");
    }
    assert!(captured[2].1.to_string().contains('7'));
}

#[test]
fn disabled_missing_and_malformed_endpoints_do_not_create_exporters() {
    assert!(
        build_exporters(&config(None), transport())
            .unwrap()
            .is_none()
    );
    let mut disabled = config(Some("not a url".into()));
    disabled.disabled = true;
    assert!(build_exporters(&disabled, transport()).unwrap().is_none());
    for endpoint in [
        "",
        "not a url",
        "ftp://example.test",
        "http://user:password@example.test",
        "http://@example.test",
        "http://example.test/?secret=x",
        "http://example.test/#fragment",
    ] {
        assert!(
            build_exporters(&config(Some(endpoint.into())), transport()).is_err(),
            "accepted {endpoint}"
        );
    }
}

async fn failed_log_export(response: Vec<u8>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!("http://{}", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut request = [0; 4096];
        assert!(stream.read(&mut request).await.unwrap() > 0);
        stream.write_all(&response).await.unwrap();
    });
    let exporters = build_exporters(&config(Some(endpoint)), transport())
        .unwrap()
        .unwrap();
    let provider = SdkLoggerProvider::builder()
        .with_resource(Resource::builder_empty().build())
        .build();
    let logger = provider.logger("failure-test");
    let mut record = logger.create_log_record();
    record.set_body("failure-test".into());
    record.set_observed_timestamp(SystemTime::UNIX_EPOCH);
    let scope = InstrumentationScope::builder("failure-test").build();
    let error = exporters
        .logs
        .export(LogBatch::new(&[(&record, &scope)]))
        .await
        .unwrap_err();
    server.await.unwrap();
    error.to_string()
}

#[tokio::test]
async fn redirect_is_not_followed_and_failure_is_redacted() {
    let target = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let location = format!("http://{}/private-target", target.local_addr().unwrap());
    let response = format!(
        "HTTP/1.1 302 Found\r\nLocation: {location}\r\nContent-Length: 15\r\nConnection: close\r\n\r\nprivate-payload"
    );
    let error = failed_log_export(response.into_bytes()).await;
    assert_eq!(
        error,
        "Operation failed: HTTP export failed with status code: 302"
    );
    assert!(!error.contains("private-payload"));
    assert!(!error.contains("private-target"));
    assert!(
        tokio::time::timeout(Duration::from_millis(200), target.accept())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn response_errors_and_oversized_bodies_are_redacted() {
    let response = b"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 15\r\nConnection: close\r\n\r\nprivate-payload".to_vec();
    let error = failed_log_export(response).await;
    assert_eq!(
        error,
        "Operation failed: HTTP export failed with status code: 500"
    );
    assert!(!error.contains("private-payload"));
    let body = "x".repeat(65537);
    let response = format!(
        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let error = failed_log_export(response.into_bytes()).await;
    assert_eq!(error, "Operation failed: HTTP export failed: network error");
}
