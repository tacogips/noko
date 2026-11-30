use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy};
use noko_redact::Redactor;
use noko_telemetry::{
    Config, EnvMap, InMemory, Propagation, RecordKind, ServiceScope, Telemetry, TelemetryRecord,
    lifecycle::Runtime, runtime::ScopedTracing,
};
use serde_json::Value;
use std::{collections::BTreeMap, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::TcpListener,
};

fn transport() -> Arc<HttpxClient> {
    Arc::new(HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        ..Default::default()
    }))
}
async fn collector(listener: TcpListener, responses: Vec<u16>) -> Vec<(String, Value)> {
    let mut requests = Vec::new();
    for status in responses {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut raw = Vec::new();
        let end = loop {
            let mut buf = [0; 4096];
            let n = socket.read(&mut buf).await.unwrap();
            assert!(n > 0);
            raw.extend_from_slice(&buf[..n]);
            if let Some(i) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                break i + 4;
            }
        };
        let headers = std::str::from_utf8(&raw[..end]).unwrap();
        let path = headers
            .lines()
            .next()
            .unwrap()
            .split_whitespace()
            .nth(1)
            .unwrap()
            .to_owned();
        let length: usize = headers
            .lines()
            .find_map(|line| {
                let (key, value) = line.split_once(':')?;
                key.eq_ignore_ascii_case("content-length")
                    .then(|| value.trim().parse().unwrap())
            })
            .unwrap();
        while raw.len() - end < length {
            let mut buf = [0; 4096];
            let n = socket.read(&mut buf).await.unwrap();
            assert!(n > 0);
            raw.extend_from_slice(&buf[..n]);
        }
        requests.push((
            path,
            serde_json::from_slice(&raw[end..end + length]).unwrap(),
        ));
        let response = format!(
            "HTTP/1.1 {status} {}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            if status == 200 { "OK" } else { "Bad Request" }
        );
        socket.write_all(response.as_bytes()).await.unwrap();
    }
    requests
}
fn config(listener: &TcpListener) -> Config {
    let mut config = Config::from_env(&EnvMap::new(), ServiceScope::Cli).unwrap();
    config.endpoint = Some(format!("http://{}", listener.local_addr().unwrap()));
    config
}
fn event(kind: RecordKind, name: &str) -> TelemetryRecord {
    TelemetryRecord {
        kind,
        name: name.into(),
        attributes: BTreeMap::new(),
    }
}
fn metric_value(body: &Value) -> u64 {
    let metrics = body["resourceMetrics"][0]["scopeMetrics"][0]["metrics"]
        .as_array()
        .unwrap();
    let metric = metrics
        .iter()
        .find(|m| m["name"] == "noko.telemetry.dropped_records")
        .unwrap();
    metric["sum"]["dataPoints"][0]["asInt"]
        .as_str()
        .unwrap()
        .parse()
        .unwrap()
}

#[tokio::test]
async fn registered_policy_and_inbound_context_are_scrubbed_before_export() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut config = config(&listener);
    config.service_name = "opaque-fixture".into();
    let server = tokio::spawn(collector(listener, vec![200, 200]));
    let mut redactor = Redactor::new();
    redactor.register_secret("opaque-fixture");
    let safe_inbound = Propagation::parse_with_redactor(
        "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01",
        Some("vendor=ok,session=private,other=opaque-fixture,bad=secret-value"),
        Some("safe=yes,token=no,other=opaque-fixture"),
        &redactor,
    )
    .unwrap();
    assert_eq!(safe_inbound.headers()["tracestate"], "vendor=ok");
    assert_eq!(safe_inbound.headers()["baggage"], "safe=yes");
    let sink = Arc::new(InMemory::new(16, redactor).unwrap());
    let runtime = Runtime::with_sink(&config, transport(), 16, sink.clone()).unwrap();
    sink.record(TelemetryRecord {
        kind: RecordKind::Event,
        name: "event".into(),
        attributes: BTreeMap::from([
            ("operation".into(), "opaque-fixture".into()),
            ("status".into(), "healthy".into()),
        ]),
    });
    let buffered = sink.drain();
    assert_eq!(buffered[0].attributes["operation"], "[REDACTED]");
    assert_eq!(buffered[0].attributes["status"], "healthy");
    sink.record(buffered.into_iter().next().unwrap());
    let inbound = Propagation::parse(
        "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01",
        Some("vendor=ok,session=private,other=opaque-fixture,bad=secret-value"),
        Some("safe=yes,token=no,other=opaque-fixture"),
    )
    .unwrap();
    assert!(!format!("{:?}", inbound.headers()).contains("private"));
    let (scope, outbound) = ScopedTracing::for_call(sink, &inbound, "root");
    assert_eq!(outbound.headers()["tracestate"], "vendor=ok");
    assert_eq!(outbound.headers()["baggage"], "safe=yes");
    tracing::dispatcher::with_default(&scope.dispatch(), || {
        let _child = tracing::info_span!("child").entered();
    });
    drop(scope);
    runtime.flush(Duration::from_secs(5)).await.unwrap();
    let requests = server.await.unwrap();
    let wire = format!("{requests:?}");
    assert!(!wire.contains("opaque-fixture"));
    assert!(!wire.contains("private"));
    assert!(!wire.contains("secret-value"));
    assert!(wire.contains("healthy"));
    let spans = requests
        .iter()
        .find(|(p, _)| p.ends_with("traces"))
        .unwrap()
        .1["resourceSpans"][0]["scopeSpans"][0]["spans"]
        .as_array()
        .unwrap();
    for span in spans {
        assert_eq!(span["traceState"], "vendor=ok");
    }
    let root = spans.iter().find(|s| s["name"] == "root").unwrap();
    let child = spans.iter().find(|s| s["name"] == "child").unwrap();
    assert_eq!(root["traceId"], "0123456789abcdef0123456789abcdef");
    assert_eq!(child["parentSpanId"], root["spanId"]);
}

async fn received_baggage(listener: TcpListener) -> Option<String> {
    let (socket, _) = listener.accept().await.unwrap();
    let (read, mut write) = socket.into_split();
    let mut lines = BufReader::new(read).lines();
    let mut baggage = None;
    while let Some(line) = lines.next_line().await.unwrap() {
        if line.is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':')
            && name.eq_ignore_ascii_case("baggage")
        {
            assert!(baggage.replace(value.trim().to_owned()).is_none());
        }
    }
    write
        .write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
        .await
        .unwrap();
    baggage
}

#[tokio::test]
async fn percent_encoded_baggage_secrets_are_removed_before_forwarding() {
    const PARENT: &str = "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01";
    const SPACE: &str = "violet meadow";
    const UTF8: &str = "星の灯り";
    const UTF8_ENCODED: &str = "%E6%98%9F%E3%81%AE%E7%81%AF%E3%82%8A";
    const SAFE: &str = "view=%66%C3%A9%3B%2C%3D+%25;hint=%2f, plus=violet+meadow, escape=%2520";
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let config = config(&listener);
    let exporter = tokio::spawn(collector(listener, vec![200, 200]));
    let downstream = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let destination = format!("http://{}/observe", downstream.local_addr().unwrap());
    let downstream = tokio::spawn(received_baggage(downstream));

    let mut redactor = Redactor::new();
    redactor.register_secret(SPACE);
    redactor.register_secret(UTF8);
    redactor.register_secret("opaque%2fmarker");
    let baggage = format!(
        "{SAFE},plain=violet%20meadow,unicode={UTF8_ENCODED},detail=u;note=violet%20meadow,raw=opaque%2fmarker,bad=%fF,control=%0D%0a"
    );
    let prefiltered =
        Propagation::parse_with_redactor(PARENT, None, Some(&baggage), &redactor).unwrap();
    assert!(prefiltered.headers()["baggage"] == SAFE);
    let safe = Propagation::parse_with_redactor(PARENT, None, Some(SAFE), &redactor).unwrap();
    assert!(safe.headers()["baggage"] == SAFE);

    let sink = Arc::new(InMemory::new(16, redactor).unwrap());
    let client = transport();
    let runtime = Runtime::with_sink(&config, client.clone(), 16, sink.clone()).unwrap();
    let inbound = Propagation::parse(PARENT, None, Some(&baggage)).unwrap();
    let (scope, outbound) = ScopedTracing::for_call(sink.clone(), &inbound, "forwarded");
    assert!(outbound.headers()["baggage"] == SAFE);
    let mut request = http::Request::get(destination);
    for (name, value) in outbound.headers() {
        request = request.header(name, value);
    }
    let cancel = tokio_util::sync::CancellationToken::new();
    let response = tokio::time::timeout(
        Duration::from_secs(5),
        client.execute(request.body(bytes::Bytes::new()).unwrap(), &cancel),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(response.status(), 204);
    assert!(downstream.await.unwrap().as_deref() == Some(SAFE));

    sink.record(TelemetryRecord {
        kind: RecordKind::Event,
        name: "redaction-control".into(),
        attributes: BTreeMap::from([
            ("operation".into(), SPACE.into()),
            ("component".into(), UTF8.into()),
            ("status".into(), "healthy".into()),
        ]),
    });
    drop(scope);
    runtime.flush(Duration::from_secs(5)).await.unwrap();
    let requests = exporter.await.unwrap();
    let json = serde_json::to_string(&requests).unwrap();
    for forbidden in [
        SPACE,
        UTF8,
        "violet%20meadow",
        UTF8_ENCODED,
        "opaque%2fmarker",
    ] {
        assert!(!json.contains(forbidden));
    }
    assert_eq!(json.matches("[REDACTED]").count(), 2);
    assert!(json.contains("healthy"));
}

#[tokio::test]
async fn local_call_outbound_matches_exported_root_and_child() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let config = config(&listener);
    let server = tokio::spawn(collector(listener, vec![200]));
    let runtime = Runtime::new(&config, transport(), 8).unwrap();
    let (scope, outbound) = ScopedTracing::for_local_call(runtime.sink(), "local-root");
    let header = outbound.headers()["traceparent"].clone();
    tracing::dispatcher::with_default(&scope.dispatch(), || {
        let _child = tracing::info_span!("child").entered();
    });
    drop(scope);
    runtime.flush(Duration::from_secs(5)).await.unwrap();
    let requests = server.await.unwrap();
    let spans = requests[0].1["resourceSpans"][0]["scopeSpans"][0]["spans"]
        .as_array()
        .unwrap();
    let root = spans.iter().find(|s| s["name"] == "local-root").unwrap();
    let child = spans.iter().find(|s| s["name"] == "child").unwrap();
    assert_eq!(root["traceId"], &header[3..35]);
    assert_eq!(root["spanId"], &header[36..52]);
    assert_ne!(&header[3..35], "00000000000000000000000000000000");
    assert_ne!(&header[36..52], "0000000000000000");
    assert!(root.get("parentSpanId").is_none_or(|v| {
        v.as_str()
            .is_some_and(|v| v.is_empty() || v == "0000000000000000")
    }));
    assert_eq!(child["parentSpanId"], root["spanId"]);
}

async fn failure_sequence(statuses: Vec<u16>, expected_drops: u64, expected_paths: &[&str]) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let config = config(&listener);
    let server = tokio::spawn(collector(listener, statuses));
    let runtime = Runtime::new(&config, transport(), 8).unwrap();
    runtime.sink().record(event(RecordKind::Event, "event"));
    runtime.sink().record(event(RecordKind::Span, "span"));
    assert!(runtime.flush(Duration::from_secs(5)).await.is_err());
    assert_eq!(runtime.sink().dropped(), expected_drops);
    assert!(runtime.flush(Duration::from_secs(5)).await.is_err());
    assert_eq!(runtime.sink().dropped(), expected_drops);
    assert_eq!(runtime.flush(Duration::from_secs(5)).await.unwrap(), 0);
    let requests = server.await.unwrap();
    assert_eq!(requests.len(), expected_paths.len());
    for ((path, _), expected) in requests.iter().zip(expected_paths) {
        assert!(path.ends_with(expected));
    }
    assert_eq!(
        metric_value(&requests[requests.len() - 2].1),
        expected_drops
    );
    assert_eq!(
        metric_value(&requests[requests.len() - 1].1),
        expected_drops
    );
}
#[tokio::test]
async fn delivered_logs_are_not_counted_when_trace_fails_and_metric_retries() {
    failure_sequence(
        vec![200, 400, 400, 200],
        1,
        &["logs", "traces", "metrics", "metrics"],
    )
    .await;
}
#[tokio::test]
async fn log_failure_counts_both_records_and_retries_metric_once() {
    failure_sequence(vec![400, 400, 200], 2, &["logs", "metrics", "metrics"]).await;
}

#[tokio::test]
async fn metric_only_failure_is_retained_for_empty_buffer_retry() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let config = config(&listener);
    let server = tokio::spawn(collector(listener, vec![400, 200]));
    let runtime = Runtime::new(&config, transport(), 8).unwrap();
    runtime
        .sink()
        .record(event(RecordKind::Metric, "work.count"));
    assert!(runtime.flush(Duration::from_secs(5)).await.is_err());
    assert_eq!(runtime.sink().dropped(), 0);
    assert_eq!(runtime.flush(Duration::from_secs(5)).await.unwrap(), 0);
    let requests = server.await.unwrap();
    assert_eq!(requests.len(), 2);
    assert!(requests.iter().all(|(p, _)| p.ends_with("metrics")));
    for (_, body) in requests {
        let metrics = body["resourceMetrics"][0]["scopeMetrics"][0]["metrics"]
            .as_array()
            .unwrap();
        let metric = metrics.iter().find(|m| m["name"] == "work.count").unwrap();
        assert_eq!(metric["sum"]["dataPoints"][0]["asInt"], "1");
    }
}

#[tokio::test]
async fn earlier_failure_does_not_accumulate_dropped_metric() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let config = config(&listener);
    let server = tokio::spawn(collector(listener, vec![400, 200]));
    let runtime = Runtime::new(&config, transport(), 8).unwrap();
    runtime.sink().record(event(RecordKind::Event, "event"));
    runtime
        .sink()
        .record(event(RecordKind::Metric, "phantom.count"));
    assert!(runtime.flush(Duration::from_secs(5)).await.is_err());
    assert_eq!(runtime.sink().dropped(), 2);
    assert_eq!(runtime.flush(Duration::from_secs(5)).await.unwrap(), 0);
    let requests = server.await.unwrap();
    assert_eq!(requests.len(), 2);
    assert!(requests[0].0.ends_with("logs"));
    assert!(requests[1].0.ends_with("metrics"));
    assert_eq!(metric_value(&requests[1].1), 2);
    assert!(!requests[1].1.to_string().contains("phantom.count"));
}
