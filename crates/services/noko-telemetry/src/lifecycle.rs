//! Explicit, asynchronous OTLP export lifecycle for an injected host buffer.
use crate::{
    Config, InMemory, RecordKind,
    export::{Exporters, build_exporters},
};
use noko_httpx::HttpDoer;
use noko_redact::Redactor;
use opentelemetry::{
    InstrumentationScope, KeyValue,
    logs::{LogRecord, Logger, LoggerProvider},
    metrics::MeterProvider,
    trace::{SpanContext, SpanId, SpanKind, Status, TraceFlags, TraceState},
};
use opentelemetry_sdk::{
    Resource,
    error::OTelSdkResult,
    logs::{LogBatch, LogExporter, SdkLoggerProvider},
    metrics::{
        InstrumentKind, ManualReader, Pipeline, SdkMeterProvider, Temporality,
        data::ResourceMetrics, exporter::PushMetricExporter, reader::MetricReader,
    },
    trace::{IdGenerator, RandomIdGenerator, SpanData, SpanEvents, SpanExporter, SpanLinks},
};
use std::{
    sync::{Arc, Weak},
    time::{Duration, SystemTime},
};
use tokio::sync::Mutex;

#[derive(Clone, Debug, Default)]
struct SharedReader(Arc<ManualReader>);
impl MetricReader for SharedReader {
    fn register_pipeline(&self, p: Weak<Pipeline>) {
        self.0.register_pipeline(p);
    }
    fn collect(&self, m: &mut ResourceMetrics) -> OTelSdkResult {
        self.0.collect(m)
    }
    fn force_flush(&self) -> OTelSdkResult {
        self.0.force_flush()
    }
    fn shutdown_with_timeout(&self, d: Duration) -> OTelSdkResult {
        self.0.shutdown_with_timeout(d)
    }
    fn temporality(&self, k: InstrumentKind) -> Temporality {
        self.0.temporality(k)
    }
}
struct BatchGuard<'a> {
    buffer: &'a InMemory,
    count: usize,
}
impl Drop for BatchGuard<'_> {
    fn drop(&mut self) {
        self.buffer.record_loss(self.count);
    }
}
struct State {
    exporters: Option<Exporters>,
    reader: SharedReader,
    meter: SdkMeterProvider,
    logger: SdkLoggerProvider,
    pending_metrics: bool,
    accounted_drops: u64,
    exported_drops: u64,
    closed: bool,
}
/// Host-owned telemetry buffer and explicit async flush/shutdown control.
pub struct Runtime {
    buffer: Arc<InMemory>,
    state: Mutex<State>,
    batch_size: usize,
}
impl Runtime {
    /// Construct a runtime using only injected configuration and transport.
    pub fn new(
        config: &Config,
        transport: Arc<dyn HttpDoer>,
        batch_size: usize,
    ) -> Result<Self, &'static str> {
        let buffer = Arc::new(InMemory::new(config.max_buffer_records, Redactor::new())?);
        Self::with_sink(config, transport, batch_size, buffer)
    }
    /// Construct a runtime with an explicitly configured host privacy policy.
    pub fn with_sink(
        config: &Config,
        transport: Arc<dyn HttpDoer>,
        batch_size: usize,
        buffer: Arc<InMemory>,
    ) -> Result<Self, &'static str> {
        if batch_size == 0 {
            return Err("invalid telemetry batch size");
        }
        let resource = Resource::builder_empty()
            .with_attribute(KeyValue::new(
                "service.name",
                crate::scrub(&config.service_name, &buffer.redactor),
            ))
            .build();
        let mut exporters = build_exporters(config, transport)?;
        if let Some(e) = exporters.as_mut() {
            e.logs.set_resource(&resource);
            e.traces.set_resource(&resource);
        }
        let reader = SharedReader::default();
        let meter = SdkMeterProvider::builder()
            .with_reader(reader.clone())
            .with_resource(resource.clone())
            .build();
        let logger = SdkLoggerProvider::builder().with_resource(resource).build();
        Ok(Self {
            buffer,
            state: Mutex::new(State {
                exporters,
                reader,
                meter,
                logger,
                pending_metrics: false,
                accounted_drops: 0,
                exported_drops: 0,
                closed: false,
            }),
            batch_size,
        })
    }
    /// Return the bounded, privacy-filtered host sink.
    pub fn sink(&self) -> Arc<InMemory> {
        Arc::clone(&self.buffer)
    }
    /// Export at most one batch with an overall deadline. A failed batch is discarded.
    pub async fn flush(&self, deadline: Duration) -> Result<usize, &'static str> {
        tokio::time::timeout(deadline, self.flush_inner())
            .await
            .map_err(|_| "telemetry flush timed out")?
    }
    async fn flush_inner(&self) -> Result<usize, &'static str> {
        let mut state = self.state.lock().await;
        if state.closed {
            return Err("telemetry is shut down");
        }
        let records = self.buffer.drain_buffered(self.batch_size);
        let count = records.len();
        if state.exporters.is_none()
            || (count == 0
                && !state.pending_metrics
                && self.buffer.dropped() == state.exported_drops)
        {
            return Ok(count);
        }
        let mut batch_guard = BatchGuard {
            buffer: &self.buffer,
            count,
        };
        // A second admission pass protects against future alternate producers.
        let scope = InstrumentationScope::builder("noko-telemetry").build();
        let logger = state.logger.logger("noko-telemetry");
        let mut logs = Vec::new();
        let mut spans = Vec::new();
        let mut pending_records = Vec::new();
        let ids = RandomIdGenerator::default();
        for mut buffered in records {
            self.buffer.sanitize(&mut buffered.record);
            if let Some(link) = &mut buffered.link {
                link.context = self.buffer.sanitize_context(&link.context);
            }
            let record = buffered.record;
            let attrs: Vec<_> = record
                .attributes
                .into_iter()
                .map(|(k, v)| KeyValue::new(k, v))
                .collect();
            match record.kind {
                RecordKind::Event => {
                    let mut log = logger.create_log_record();
                    log.set_observed_timestamp(SystemTime::now());
                    log.set_body(record.name.into());
                    for a in attrs {
                        log.add_attribute(a.key, a.value.to_string());
                    }
                    logs.push(log);
                }
                RecordKind::Span => {
                    spans.push(SpanData {
                        span_context: buffered.link.as_ref().map_or_else(
                            || {
                                SpanContext::new(
                                    ids.new_trace_id(),
                                    ids.new_span_id(),
                                    TraceFlags::SAMPLED,
                                    false,
                                    TraceState::default(),
                                )
                            },
                            |link| link.context.clone(),
                        ),
                        parent_span_id: buffered
                            .link
                            .as_ref()
                            .map_or(SpanId::INVALID, |link| link.parent),
                        parent_span_is_remote: buffered
                            .link
                            .as_ref()
                            .is_some_and(|link| link.remote),
                        span_kind: SpanKind::Internal,
                        name: record.name.into(),
                        start_time: buffered.start,
                        end_time: buffered.end,
                        attributes: attrs,
                        dropped_attributes_count: 0,
                        events: SpanEvents::default(),
                        links: SpanLinks::default(),
                        status: Status::Unset,
                        instrumentation_scope: scope.clone(),
                    });
                }
                RecordKind::Metric => pending_records.push((record.name, attrs)),
            }
        }
        let dropped = self.buffer.dropped();
        let delta = dropped.saturating_sub(state.accounted_drops);
        if delta > 0 {
            state
                .meter
                .meter("noko-telemetry")
                .u64_counter("noko.telemetry.dropped_records")
                .build()
                .add(delta, &[]);
            state.accounted_drops = dropped;
        }
        if !logs.is_empty() {
            let refs: Vec<_> = logs.iter().map(|r| (r, &scope)).collect();
            state
                .exporters
                .as_ref()
                .ok_or("telemetry unavailable")?
                .logs
                .export(LogBatch::new(&refs))
                .await
                .map_err(|_| "telemetry log export failed")?;
            batch_guard.count -= logs.len();
        }
        if !spans.is_empty() {
            let span_count = spans.len();
            state
                .exporters
                .as_ref()
                .ok_or("telemetry unavailable")?
                .traces
                .export(spans)
                .await
                .map_err(|_| "telemetry span export failed")?;
            batch_guard.count -= span_count;
        }
        for (name, attrs) in pending_records {
            state
                .meter
                .meter("noko-telemetry")
                .u64_counter(name)
                .build()
                .add(1, &attrs);
            batch_guard.count -= 1;
            state.pending_metrics = true;
        }
        let mut metrics = ResourceMetrics::default();
        state
            .reader
            .collect(&mut metrics)
            .map_err(|_| "telemetry metric collection failed")?;
        if metrics.scope_metrics().next().is_some() {
            state.pending_metrics = true;
            state
                .exporters
                .as_ref()
                .ok_or("telemetry unavailable")?
                .metrics
                .export(&metrics)
                .await
                .map_err(|_| "telemetry metric export failed")?;
        }
        state.exported_drops = dropped;
        state.pending_metrics = false;
        batch_guard.count = 0;
        Ok(count)
    }
    /// Flush bounded batches until empty or the deadline expires, then close.
    pub async fn shutdown(&self, deadline: Duration) -> Result<(), &'static str> {
        self.buffer.close_admission();
        tokio::time::timeout(deadline, async {
            loop {
                if self.flush_inner().await? < self.batch_size {
                    break;
                }
            }
            let mut state = self.state.lock().await;
            state.closed = true;
            if let Some(e) = &state.exporters {
                e.logs.shutdown().map_err(|_| "telemetry shutdown failed")?;
                e.traces
                    .shutdown()
                    .map_err(|_| "telemetry shutdown failed")?;
                e.metrics
                    .shutdown()
                    .map_err(|_| "telemetry shutdown failed")?;
            }
            Ok(())
        })
        .await
        .map_err(|_| "telemetry shutdown timed out")?
    }
}
