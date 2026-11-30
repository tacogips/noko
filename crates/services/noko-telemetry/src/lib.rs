//! Privacy-preserving, bounded telemetry producer and OTLP export adapters.
pub mod export;
pub mod lifecycle;
mod propagation;
pub mod runtime;
use noko_redact::{REDACTED_MARKER, Redactor};
pub use propagation::Propagation;
use std::collections::{BTreeMap, VecDeque};
use std::io::{self, Write};
use std::sync::Mutex;

/// Trusted, explicitly supplied environment values; never reads the process environment.
pub type EnvMap = BTreeMap<String, String>;
/// Default maximum number of buffered records.
pub const DEFAULT_CAPACITY: usize = 2048;
/// The supported host scopes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ServiceScope {
    Cli,
    Serve,
    EventsServe,
    App,
}
impl ServiceScope {
    /// Default service name for this scope.
    pub fn service_name(self) -> &'static str {
        match self {
            Self::Cli => "noko-cli",
            Self::Serve => "noko-serve",
            Self::EventsServe => "noko-events-serve",
            Self::App => "noko-app",
        }
    }
}
/// Configuration derived exclusively from an injected map.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Config {
    pub disabled: bool,
    pub endpoint: Option<String>,
    pub service_name: String,
    pub max_buffer_records: usize,
}
impl Config {
    /// Build configuration, preferring NOKO values over legacy RIELA values.
    pub fn from_env(env: &EnvMap, scope: ServiceScope) -> Result<Self, &'static str> {
        let get = |suffix: &str| {
            env.get(&format!("NOKO_OTEL_{suffix}"))
                .or_else(|| env.get(&format!("RIELA_OTEL_{suffix}")))
        };
        let disabled = env
            .get("OTEL_SDK_DISABLED")
            .is_some_and(|v| v.eq_ignore_ascii_case("true"));
        let endpoint = get("ENDPOINT")
            .or_else(|| env.get("OTEL_EXPORTER_OTLP_ENDPOINT"))
            .cloned();
        let service_name = get("SERVICE_NAME")
            .cloned()
            .unwrap_or_else(|| scope.service_name().to_owned());
        let max_buffer_records = match get("MAX_BUFFER_RECORDS") {
            Some(v) => v
                .parse::<usize>()
                .ok()
                .filter(|n| *n > 0)
                .ok_or("invalid telemetry capacity")?,
            None => DEFAULT_CAPACITY,
        };
        Ok(Self {
            disabled,
            endpoint,
            service_name,
            max_buffer_records,
        })
    }
}
/// Record kind for exporter and tracing adapters.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RecordKind {
    Span,
    Event,
    Metric,
}
/// A drainable record. Attributes are filtered at admission.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TelemetryRecord {
    pub kind: RecordKind,
    pub name: String,
    pub attributes: BTreeMap<String, String>,
}
/// Sink for producer records.
pub trait Telemetry: Send + Sync {
    fn record(&self, event: TelemetryRecord);
}
/// Sink that discards records.
#[derive(Debug, Default)]
pub struct NoOp;
impl Telemetry for NoOp {
    fn record(&self, _: TelemetryRecord) {}
}
#[derive(Clone)]
struct SpanLink {
    context: opentelemetry::trace::SpanContext,
    parent: opentelemetry::trace::SpanId,
    remote: bool,
}
struct BufferedRecord {
    record: TelemetryRecord,
    link: Option<SpanLink>,
    start: std::time::SystemTime,
    end: std::time::SystemTime,
}
#[derive(Default)]
struct State {
    records: VecDeque<BufferedRecord>,
    dropped: u64,
    closed: bool,
}
/// Thread-safe bounded ring with privacy filtering before storage.
pub struct InMemory {
    capacity: usize,
    redactor: Redactor,
    state: Mutex<State>,
}
impl InMemory {
    /// Create a buffer; zero capacity is rejected.
    pub fn new(capacity: usize, redactor: Redactor) -> Result<Self, &'static str> {
        if capacity == 0 {
            return Err("invalid telemetry capacity");
        }
        Ok(Self {
            capacity,
            redactor,
            state: Mutex::new(State::default()),
        })
    }
    /// Drain records in admission order.
    pub fn drain(&self) -> Vec<TelemetryRecord> {
        self.drain_limit(usize::MAX)
    }
    /// Drain at most `limit` records in admission order.
    pub fn drain_limit(&self, limit: usize) -> Vec<TelemetryRecord> {
        self.drain_buffered(limit)
            .into_iter()
            .map(|r| r.record)
            .collect()
    }
    fn drain_buffered(&self, limit: usize) -> Vec<BufferedRecord> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let count = limit.min(state.records.len());
        state.records.drain(..count).collect()
    }
    fn close_admission(&self) {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).closed = true;
    }
    fn record_loss(&self, count: usize) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.dropped = state.dropped.saturating_add(count as u64);
    }
    /// Number of records evicted or discarded during export since construction.
    pub fn dropped(&self) -> u64 {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).dropped
    }
}
impl Default for InMemory {
    fn default() -> Self {
        Self {
            capacity: DEFAULT_CAPACITY,
            redactor: Redactor::new(),
            state: Mutex::new(State::default()),
        }
    }
}
fn sensitive(value: &str) -> bool {
    let lower = value.to_ascii_lowercase();
    [
        "token",
        "secret",
        "password",
        "authorization",
        "cookie",
        "apikey",
        "api_key",
        "api-key",
        "session",
    ]
    .iter()
    .any(|s| lower.contains(s))
}
fn scrub(value: &str, redactor: &Redactor) -> String {
    if sensitive(value) {
        return REDACTED_MARKER.to_owned();
    }
    redactor.redact_str(value).chars().take(256).collect()
}
/// Explicit safe field names; unrecognized attributes are discarded.
pub const ALLOWED_ATTRIBUTES: &[&str] = &[
    "service.name",
    "operation",
    "status",
    "error.type",
    "http.request.method",
    "http.response.status_code",
    "duration_ms",
    "count",
    "component",
];
impl InMemory {
    fn sanitize_propagation(&self, propagation: &mut Propagation) {
        propagation.sanitize(&self.redactor);
    }
    fn sanitize_context(
        &self,
        context: &opentelemetry::trace::SpanContext,
    ) -> opentelemetry::trace::SpanContext {
        use opentelemetry::trace::{SpanContext, TraceState};
        let state = context.trace_state().header();
        let filtered = state
            .split(',')
            .filter(|member| !sensitive(member) && self.redactor.redact_str(member) == *member)
            .collect::<Vec<_>>()
            .join(",");
        SpanContext::new(
            context.trace_id(),
            context.span_id(),
            context.trace_flags(),
            context.is_remote(),
            filtered.parse::<TraceState>().unwrap_or_default(),
        )
    }
    fn sanitize(&self, event: &mut TelemetryRecord) {
        event.name = scrub(&event.name, &self.redactor);
        event
            .attributes
            .retain(|k, _| ALLOWED_ATTRIBUTES.contains(&k.as_str()) && !sensitive(k));
        for value in event.attributes.values_mut() {
            *value = scrub(value, &self.redactor);
        }
    }
    fn record_linked(&self, event: TelemetryRecord, link: Option<SpanLink>) {
        let now = std::time::SystemTime::now();
        self.record_timed(event, link, now, now);
    }
    fn record_timed(
        &self,
        mut event: TelemetryRecord,
        mut link: Option<SpanLink>,
        start: std::time::SystemTime,
        end: std::time::SystemTime,
    ) {
        self.sanitize(&mut event);
        if let Some(link) = &mut link {
            link.context = self.sanitize_context(&link.context);
        }
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if state.closed {
            state.dropped = state.dropped.saturating_add(1);
            return;
        }
        if state.records.len() == self.capacity {
            state.records.pop_front();
            state.dropped += 1;
        }
        state.records.push_back(BufferedRecord {
            record: event,
            link,
            start,
            end,
        });
    }
}
impl Telemetry for InMemory {
    fn record(&self, event: TelemetryRecord) {
        self.record_linked(event, None);
    }
}
/// Writes all bytes, retrying interrupted writes and treating broken pipes as closed streams.
pub fn write_stream(writer: &mut impl Write, mut bytes: &[u8]) -> io::Result<()> {
    while !bytes.is_empty() {
        match writer.write(bytes) {
            Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
            Ok(n) => bytes = &bytes[n..],
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) if e.kind() == io::ErrorKind::BrokenPipe => return Ok(()),
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

#[cfg(test)]
mod privacy_tests {
    use super::*;
    use opentelemetry::trace::{SpanContext, SpanId, TraceFlags, TraceId, TraceState};

    #[test]
    fn buffered_span_context_drops_sensitive_members() {
        let mut redactor = Redactor::new();
        redactor.register_secret("opaque-fixture");
        let sink = InMemory::new(4, redactor).unwrap();
        let trace = TraceId::from_hex("0123456789abcdef0123456789abcdef").unwrap();
        let span = SpanId::from_hex("0123456789abcdef").unwrap();
        let parent = SpanId::from_hex("fedcba9876543210").unwrap();
        let context = SpanContext::new(
            trace,
            span,
            TraceFlags::SAMPLED,
            false,
            "vendor=ok,session=private,other=opaque-fixture,bad=secret-value"
                .parse::<TraceState>()
                .unwrap(),
        );
        sink.record_linked(
            TelemetryRecord {
                kind: RecordKind::Span,
                name: "root".into(),
                attributes: BTreeMap::new(),
            },
            Some(SpanLink {
                context,
                parent,
                remote: true,
            }),
        );
        let state = sink.state.lock().unwrap();
        let link = state.records[0].link.as_ref().unwrap();
        assert_eq!(link.context.trace_state().header(), "vendor=ok");
        assert_eq!(link.context.trace_id(), trace);
        assert_eq!(link.context.span_id(), span);
        assert_eq!(link.parent, parent);
    }
}
