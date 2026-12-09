use noko_redact::Redactor;
use noko_telemetry::{
    Config, EnvMap, InMemory, NoOp, Propagation, RecordKind, ServiceScope, Telemetry,
    TelemetryRecord, write_stream,
};
use std::{
    collections::BTreeMap,
    io::{self, Write},
    sync::Arc,
};
fn record(name: &str, attributes: &[(&str, &str)]) -> TelemetryRecord {
    TelemetryRecord {
        kind: RecordKind::Event,
        name: name.into(),
        attributes: attributes
            .iter()
            .map(|(k, v)| ((*k).into(), (*v).into()))
            .collect(),
    }
}
#[test]
fn config_uses_injected_precedence_and_defaults() {
    let mut env = EnvMap::new();
    for (scope, expected) in [
        (ServiceScope::Cli, "noko-cli"),
        (ServiceScope::Serve, "noko-serve"),
        (ServiceScope::EventsServe, "noko-events-serve"),
        (ServiceScope::App, "noko-app"),
    ] {
        let c = Config::from_env(&env, scope).unwrap();
        assert_eq!(c.service_name, expected);
        assert_eq!(c.max_buffer_records, 2048);
    }
    env.insert("NOKO_OTEL_SERVICE_NAME".into(), "preferred".into());
    env.insert("OTEL_SDK_DISABLED".into(), "true".into());
    env.insert(
        "OTEL_EXPORTER_OTLP_ENDPOINT".into(),
        "https://example.invalid".into(),
    );
    let c = Config::from_env(&env, ServiceScope::Cli).unwrap();
    assert_eq!(c.service_name, "preferred");
    assert!(c.disabled);
    assert_eq!(c.endpoint.as_deref(), Some("https://example.invalid"));
    env.insert("NOKO_OTEL_MAX_BUFFER_RECORDS".into(), "0".into());
    assert!(Config::from_env(&env, ServiceScope::Cli).is_err());
}
#[test]
fn legacy_riela_values_are_ignored() {
    let mut env = EnvMap::new();
    env.insert(
        "RIELA_OTEL_ENDPOINT".into(),
        "https://legacy.example.invalid".into(),
    );
    env.insert("RIELA_OTEL_SERVICE_NAME".into(), "legacy".into());
    env.insert("RIELA_OTEL_MAX_BUFFER_RECORDS".into(), "0".into());
    let c = Config::from_env(&env, ServiceScope::Cli).unwrap();
    assert_eq!(
        c,
        Config::from_env(&EnvMap::new(), ServiceScope::Cli).unwrap()
    );
    assert_eq!(c.endpoint, None);
    assert_eq!(c.service_name, "noko-cli");
    assert_eq!(c.max_buffer_records, 2048);
    env.insert(
        "OTEL_EXPORTER_OTLP_ENDPOINT".into(),
        "https://example.invalid".into(),
    );
    let c = Config::from_env(&env, ServiceScope::Cli).unwrap();
    assert_eq!(c.endpoint.as_deref(), Some("https://example.invalid"));
}
#[test]
fn admission_scrubs_and_evicts_oldest() {
    let mut redactor = Redactor::new();
    redactor.register_secret("synthetic-value");
    let sink = InMemory::new(2, redactor).unwrap();
    sink.record(record("first", &[]));
    sink.record(record("second", &[]));
    sink.record(record(
        "third",
        &[
            ("status", "some API_KEY text"),
            ("operation", "synthetic-value"),
            ("private", "ignored"),
            ("component", &"x".repeat(300)),
        ],
    ));
    assert_eq!(sink.dropped(), 1);
    let records = sink.drain();
    assert_eq!(records[0].name, "second");
    let attrs = &records[1].attributes;
    assert_eq!(attrs["status"], "[REDACTED]");
    assert_eq!(attrs["operation"], "[REDACTED]");
    assert_eq!(attrs["component"].len(), 256);
    assert!(!attrs.contains_key("private"));
    assert!(sink.drain().is_empty());
    NoOp.record(record("ignored", &[]));
}
#[test]
fn concurrent_admission_counts_every_eviction() {
    let sink = Arc::new(InMemory::new(10, Redactor::new()).unwrap());
    let threads: Vec<_> = (0..4)
        .map(|_| {
            let sink = sink.clone();
            std::thread::spawn(move || {
                for _ in 0..100 {
                    sink.record(record("event", &[]));
                }
            })
        })
        .collect();
    for thread in threads {
        thread.join().unwrap();
    }
    assert_eq!(sink.dropped(), 390);
    assert_eq!(sink.drain().len(), 10);
}
#[test]
fn propagation_validates_and_round_trips() {
    let parent = "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01";
    let p = Propagation::parse(parent, Some("vendor=value"), Some("item=value;prop=ok")).unwrap();
    assert_eq!(
        p.headers(),
        BTreeMap::from([
            ("traceparent".into(), parent.into()),
            ("tracestate".into(), "vendor=value".into()),
            ("baggage".into(), "item=value;prop=ok".into())
        ])
    );
    assert!(
        Propagation::parse(
            "00-00000000000000000000000000000000-0123456789abcdef-01",
            None,
            None
        )
        .is_err()
    );
    assert!(Propagation::parse(parent, Some("x=a,x=b"), None).is_err());
    for bad in ["a@@b=v", "1simple=v", "a@1system=v", "@system=v"] {
        assert!(Propagation::parse(parent, Some(bad), None).is_err());
    }
    assert!(Propagation::parse(parent, Some("1tenant@system=value"), Some("x=ok%20value")).is_ok());
    for bad in ["x=%", "x=%GG", "x=a%2"] {
        assert!(Propagation::parse(parent, None, Some(bad)).is_err());
    }
    assert!(Propagation::parse(parent, None, Some("x=a\r\nInjected: b")).is_err());
}
struct Writer {
    calls: usize,
    output: Vec<u8>,
    broken: bool,
}
impl Write for Writer {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.calls += 1;
        if self.calls == 1 {
            return Err(io::ErrorKind::Interrupted.into());
        }
        if self.broken {
            return Err(io::ErrorKind::BrokenPipe.into());
        }
        let n = bytes.len().min(2);
        self.output.extend_from_slice(&bytes[..n]);
        Ok(n)
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
#[test]
fn stream_retries_interrupted_and_handles_broken_pipe() {
    let mut w = Writer {
        calls: 0,
        output: vec![],
        broken: false,
    };
    write_stream(&mut w, b"hello").unwrap();
    assert_eq!(w.output, b"hello");
    let mut broken = Writer {
        calls: 0,
        output: vec![],
        broken: true,
    };
    assert!(write_stream(&mut broken, b"hello").is_ok());
}
