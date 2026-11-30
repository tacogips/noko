use noko_redact::Redactor;
use noko_telemetry::{InMemory, RecordKind, runtime::ScopedTracing};
use std::sync::Arc;

#[test]
fn tracing_dispatch_is_scoped_and_records_are_filtered_and_bounded() {
    let first = Arc::new(InMemory::new(2, Redactor::new()).unwrap());
    let second = Arc::new(InMemory::new(2, Redactor::new()).unwrap());
    let one = ScopedTracing::new(first.clone());
    let two = ScopedTracing::new(second.clone());
    tracing::dispatcher::with_default(&one.dispatch(), || {
        tracing::info!(operation = "safe", password = "never-record", "first");
        let _span = tracing::info_span!("work", operation = "secret-value").entered();
        tracing::info!(status = "ok", "last");
    });
    tracing::dispatcher::with_default(&two.dispatch(), || tracing::info!(status = "other"));
    assert_eq!(first.dropped(), 1);
    let first_batch = first.drain_limit(1);
    assert_eq!(first_batch.len(), 1);
    assert_eq!(first_batch[0].kind, RecordKind::Event);
    assert!(!format!("{first_batch:?}").contains("secret-value"));
    let remaining = first.drain();
    assert_eq!(remaining.len(), 1);
    assert_eq!(remaining[0].kind, RecordKind::Span);
    assert!(!format!("{remaining:?}").contains("secret-value"));
    assert_eq!(second.drain().len(), 1);
}
