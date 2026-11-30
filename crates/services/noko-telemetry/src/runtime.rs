//! Explicitly scoped tracing capture. No global subscriber is installed.
use crate::{InMemory, Propagation, RecordKind, SpanLink, Telemetry, TelemetryRecord};
use opentelemetry_sdk::trace::{IdGenerator, RandomIdGenerator};
use std::{
    cell::RefCell,
    collections::{BTreeMap, HashMap},
    fmt,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::SystemTime,
};
use tracing::{
    Event, Metadata, Subscriber,
    field::{Field, Visit},
    span::{Attributes, Id, Record},
};

static NEXT_CAPTURE: AtomicU64 = AtomicU64::new(1);
thread_local! {
    static ENTERED: RefCell<Vec<(u64, u64)>> = const { RefCell::new(Vec::new()) };
}

/// A tracing dispatcher attached to an explicitly supplied telemetry sink.
/// Use `dispatch` with `tracing::dispatcher::with_default`, or attach it to a
/// future with `tracing::instrument::WithSubscriber`.
pub struct ScopedTracing {
    dispatch: tracing::Dispatch,
}
impl ScopedTracing {
    /// Construct an isolated dispatcher for one host.
    pub fn new(sink: Arc<InMemory>) -> Self {
        Self {
            dispatch: tracing::Dispatch::new(Capture {
                sink,
                instance: NEXT_CAPTURE.fetch_add(1, Ordering::Relaxed),
                next: AtomicU64::new(1),
                parent: None,
                spans: Mutex::new(HashMap::new()),
                root: None,
            }),
        }
    }
    /// Create one inbound call scope and its outbound propagation headers.
    pub fn for_call(sink: Arc<InMemory>, inbound: &Propagation, name: &str) -> (Self, Propagation) {
        let mut clean = inbound.clone();
        sink.sanitize_propagation(&mut clean);
        let parent = clean.span_context().span_id();
        Self::with_root(sink, clean.child(), parent, true, name)
    }
    /// Create a locally initiated call and outbound headers for its root span.
    pub fn for_local_call(sink: Arc<InMemory>, name: &str) -> (Self, Propagation) {
        Self::with_root(
            sink,
            Propagation::local(),
            opentelemetry::trace::SpanId::INVALID,
            false,
            name,
        )
    }
    fn with_root(
        sink: Arc<InMemory>,
        outbound: Propagation,
        parent: opentelemetry::trace::SpanId,
        remote: bool,
        name: &str,
    ) -> (Self, Propagation) {
        let context = outbound.span_context();
        let mut root_record = TelemetryRecord {
            kind: RecordKind::Span,
            name: name.to_owned(),
            attributes: BTreeMap::new(),
        };
        sink.sanitize(&mut root_record);
        let root = PendingSpan {
            record: root_record,
            link: Some(SpanLink {
                context: context.clone(),
                parent,
                remote,
            }),
            start: SystemTime::now(),
            refs: 1,
        };
        let capture = Capture {
            sink,
            instance: NEXT_CAPTURE.fetch_add(1, Ordering::Relaxed),
            next: AtomicU64::new(1),
            parent: Some(context),
            spans: Mutex::new(HashMap::new()),
            root: Some(root),
        };
        (
            Self {
                dispatch: tracing::Dispatch::new(capture),
            },
            outbound,
        )
    }
    /// Return a cloneable dispatcher, without modifying process-wide state.
    pub fn dispatch(&self) -> tracing::Dispatch {
        self.dispatch.clone()
    }
}
struct Capture {
    instance: u64,
    sink: Arc<InMemory>,
    next: AtomicU64,
    parent: Option<opentelemetry::trace::SpanContext>,
    spans: Mutex<HashMap<u64, PendingSpan>>,
    root: Option<PendingSpan>,
}
struct PendingSpan {
    record: TelemetryRecord,
    link: Option<SpanLink>,
    start: SystemTime,
    refs: usize,
}
impl Drop for Capture {
    fn drop(&mut self) {
        if let Some(root) = self.root.take() {
            self.sink
                .record_timed(root.record, root.link, root.start, SystemTime::now());
        }
    }
}
#[derive(Default)]
struct Fields(BTreeMap<String, String>);
impl Visit for Fields {
    fn record_debug(&mut self, field: &Field, value: &dyn fmt::Debug) {
        if crate::ALLOWED_ATTRIBUTES.contains(&field.name()) {
            self.0.insert(field.name().to_owned(), format!("{value:?}"));
        }
    }
}
impl Subscriber for Capture {
    fn enabled(&self, _: &Metadata<'_>) -> bool {
        true
    }
    fn new_span(&self, span: &Attributes<'_>) -> Id {
        let mut fields = Fields::default();
        span.record(&mut fields);
        let selected = span.parent().map(Id::into_u64).or_else(|| {
            if span.is_contextual() {
                ENTERED.with(|stack| {
                    stack
                        .borrow()
                        .iter()
                        .rev()
                        .find(|(instance, _)| *instance == self.instance)
                        .map(|(_, id)| *id)
                })
            } else {
                None
            }
        });
        let active_parent = selected.and_then(|id| {
            self.spans
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(&id)
                .and_then(|span| span.link.as_ref().map(|link| link.context.clone()))
        });
        let parent = active_parent.as_ref().or_else(|| {
            if span.is_root() {
                None
            } else {
                self.parent.as_ref()
            }
        });
        let ids = RandomIdGenerator::default();
        let link = Some(match parent {
            Some(parent) => SpanLink {
                context: opentelemetry::trace::SpanContext::new(
                    parent.trace_id(),
                    ids.new_span_id(),
                    parent.trace_flags(),
                    false,
                    parent.trace_state().clone(),
                ),
                parent: parent.span_id(),
                remote: false,
            },
            None => SpanLink {
                context: opentelemetry::trace::SpanContext::new(
                    ids.new_trace_id(),
                    ids.new_span_id(),
                    opentelemetry::trace::TraceFlags::SAMPLED,
                    false,
                    opentelemetry::trace::TraceState::default(),
                ),
                parent: opentelemetry::trace::SpanId::INVALID,
                remote: false,
            },
        });
        let id = self.next.fetch_add(1, Ordering::Relaxed).max(1);
        let mut record = TelemetryRecord {
            kind: RecordKind::Span,
            name: span.metadata().name().to_owned(),
            attributes: fields.0,
        };
        self.sink.sanitize(&mut record);
        let mut spans = self.spans.lock().unwrap_or_else(|e| e.into_inner());
        if spans.len() < self.sink.capacity {
            spans.insert(
                id,
                PendingSpan {
                    record,
                    link,
                    start: SystemTime::now(),
                    refs: 1,
                },
            );
        } else {
            self.sink.record_loss(1);
        }
        Id::from_u64(id)
    }
    fn clone_span(&self, id: &Id) -> Id {
        if let Some(span) = self
            .spans
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_mut(&id.into_u64())
        {
            span.refs += 1;
        }
        id.clone()
    }
    fn try_close(&self, id: Id) -> bool {
        let mut spans = self.spans.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(span) = spans.get_mut(&id.into_u64()) {
            span.refs -= 1;
            if span.refs == 0 {
                if let Some(span) = spans.remove(&id.into_u64()) {
                    self.sink
                        .record_timed(span.record, span.link, span.start, SystemTime::now());
                }
                return true;
            }
        }
        false
    }
    fn record(&self, _: &Id, _: &Record<'_>) {}
    fn record_follows_from(&self, _: &Id, _: &Id) {}
    fn event(&self, event: &Event<'_>) {
        let mut fields = Fields::default();
        event.record(&mut fields);
        self.sink.record(TelemetryRecord {
            kind: RecordKind::Event,
            name: event.metadata().name().to_owned(),
            attributes: fields.0,
        });
    }
    fn enter(&self, id: &Id) {
        ENTERED.with(|stack| stack.borrow_mut().push((self.instance, id.into_u64())));
    }
    fn exit(&self, id: &Id) {
        ENTERED.with(|stack| {
            let mut stack = stack.borrow_mut();
            if let Some(index) = stack
                .iter()
                .rposition(|entry| *entry == (self.instance, id.into_u64()))
            {
                stack.remove(index);
            }
        });
    }
}
