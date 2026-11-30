use noko_httpx::{ClientOptions, HttpxClient, RedirectPolicy};
use noko_telemetry::{
    Config, EnvMap, RecordKind, ServiceScope, Telemetry, TelemetryRecord, lifecycle::Runtime,
};
use std::{collections::BTreeMap, sync::Arc, time::Duration};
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
async fn lifecycle_exports_filtered_signals_and_real_eviction_metric() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut config = Config::from_env(&EnvMap::new(), ServiceScope::Serve).unwrap();
    config.endpoint = Some(format!("http://{}", listener.local_addr().unwrap()));
    config.max_buffer_records = 3;
    let collector = tokio::spawn(receive(listener, 3));
    let runtime = Runtime::new(&config, transport(), 3).unwrap();
    let sink = runtime.sink();
    for (kind, name) in [
        (RecordKind::Event, "evicted"),
        (RecordKind::Event, "event"),
        (RecordKind::Span, "span"),
        (RecordKind::Metric, "measure"),
    ] {
        sink.record(TelemetryRecord {
            kind,
            name: name.into(),
            attributes: BTreeMap::from([("operation".into(), "secret-value".into())]),
        });
    }
    assert_eq!(sink.dropped(), 1);
    assert_eq!(runtime.flush(Duration::from_secs(5)).await.unwrap(), 3);
    let captured = tokio::time::timeout(Duration::from_secs(5), collector)
        .await
        .unwrap()
        .unwrap();
    for (_, body) in &captured {
        let text = body.to_string();
        assert!(text.contains("noko-serve"));
        assert!(!text.contains("secret-value"));
    }
    let metrics = captured
        .iter()
        .find(|(path, _)| path.ends_with("metrics"))
        .unwrap()
        .1
        .to_string();
    assert!(metrics.contains("noko.telemetry.dropped_records"));
    assert!(metrics.contains("measure"));
    runtime.shutdown(Duration::from_secs(5)).await.unwrap();
    assert!(runtime.flush(Duration::from_secs(1)).await.is_err());
}
#[tokio::test]
async fn missing_endpoint_drains_without_network() {
    let config = Config::from_env(&EnvMap::new(), ServiceScope::Cli).unwrap();
    let runtime = Runtime::new(&config, transport(), 1).unwrap();
    runtime.sink().record(TelemetryRecord {
        kind: RecordKind::Event,
        name: "event".into(),
        attributes: BTreeMap::new(),
    });
    assert_eq!(runtime.flush(Duration::from_secs(1)).await.unwrap(), 1);
    let sink = runtime.sink();
    runtime.shutdown(Duration::from_secs(1)).await.unwrap();
    sink.record(TelemetryRecord {
        kind: RecordKind::Event,
        name: "late".into(),
        attributes: BTreeMap::new(),
    });
    assert_eq!(sink.dropped(), 1);
    assert!(sink.drain().is_empty());
}

#[tokio::test]
async fn call_context_links_parent_and_outbound_and_preserves_span_time() {
    use noko_telemetry::{Propagation, runtime::ScopedTracing};
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!("http://{}", listener.local_addr().unwrap());
    let collector = tokio::spawn(receive(listener, 1));
    let mut config = Config::from_env(&EnvMap::new(), ServiceScope::Serve).unwrap();
    config.endpoint = Some(endpoint);
    let runtime = Runtime::new(&config, transport(), 8).unwrap();
    let inbound = Propagation::parse(
        "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01",
        Some("vendor=value"),
        Some("key=value"),
    )
    .unwrap();
    let (scope, outbound) = ScopedTracing::for_call(runtime.sink(), &inbound, "host-call");
    let headers = outbound.headers();
    assert_eq!(headers["tracestate"], "vendor=value");
    assert_eq!(headers["baggage"], "key=value");
    let outbound_id = &headers["traceparent"][36..52];
    assert_ne!(outbound_id, "0123456789abcdef");
    tracing::dispatcher::with_default(&scope.dispatch(), || {
        let _span = tracing::info_span!("work").entered();
        {
            let _nested = tracing::info_span!("nested").entered();
        }
        std::thread::sleep(Duration::from_millis(10));
    });
    drop(scope);
    runtime.flush(Duration::from_secs(5)).await.unwrap();
    let captured = collector.await.unwrap();
    let json = &captured[0].1;
    let spans = json["resourceSpans"][0]["scopeSpans"][0]["spans"]
        .as_array()
        .unwrap();
    let root = spans.iter().find(|s| s["name"] == "host-call").unwrap();
    let child = spans.iter().find(|s| s["name"] == "work").unwrap();
    assert_eq!(root["traceId"], "0123456789abcdef0123456789abcdef");
    assert_eq!(root["parentSpanId"], "0123456789abcdef");
    assert_eq!(root["spanId"], outbound_id);
    assert_eq!(root["traceState"], "vendor=value");
    assert_eq!(child["parentSpanId"], outbound_id);
    let nested = spans.iter().find(|s| s["name"] == "nested").unwrap();
    assert_eq!(nested["parentSpanId"], child["spanId"]);
    assert_eq!(nested["traceId"], root["traceId"]);
    let start: u64 = child["startTimeUnixNano"]
        .as_str()
        .unwrap()
        .parse()
        .unwrap();
    let end: u64 = child["endTimeUnixNano"].as_str().unwrap().parse().unwrap();
    assert!(end - start >= 5_000_000);
}

#[tokio::test]
async fn timeout_discards_and_counts_batch_and_shutdown_can_retry() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!("http://{}", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut buf = [0; 4096];
        assert!(stream.read(&mut buf).await.unwrap() > 0);
        tokio::time::sleep(Duration::from_millis(100)).await;
        receive(listener, 1).await
    });
    let mut config = Config::from_env(&EnvMap::new(), ServiceScope::Cli).unwrap();
    config.endpoint = Some(endpoint);
    let runtime = Runtime::new(&config, transport(), 1).unwrap();
    runtime.sink().record(TelemetryRecord {
        kind: RecordKind::Event,
        name: "event".into(),
        attributes: BTreeMap::new(),
    });
    assert_eq!(
        runtime
            .shutdown(Duration::from_millis(30))
            .await
            .unwrap_err(),
        "telemetry shutdown timed out"
    );
    assert_eq!(runtime.sink().dropped(), 1);
    runtime.shutdown(Duration::from_secs(2)).await.unwrap();
    let metrics = server.await.unwrap();
    assert!(
        metrics[0]
            .1
            .to_string()
            .contains("noko.telemetry.dropped_records")
    );
}
