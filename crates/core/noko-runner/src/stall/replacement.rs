//! Replacement instruction and partial-state evidence for a drained stalled attempt.

use std::{
    collections::VecDeque,
    sync::{Arc, Mutex, PoisonError},
};

use noko_redact::{Redactor, StreamingRedactor};
use noko_session::AdapterFuture;
use serde_json::{Value, json};

use super::handover::{HANDOVER_EVENT_COUNT, HANDOVER_EVIDENCE_BYTES, utf8_tail_within};
use crate::dispatch::{AttemptEventSink, ObservedBackendEvent, ReceiptedAttemptEventSink};

/// Maximum byte length of the payload text retained for one backend event.
pub const HANDOVER_EVENT_PAYLOAD_BYTES: usize = 512;
/// Maximum byte length of the kind retained for one backend event.
pub const HANDOVER_EVENT_KIND_BYTES: usize = 64;

/// Redacted, bounded partial state of a stalled attempt.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct HandoverEvidence {
    /// Trailing non-heartbeat events as `{kind, observedAt, payload?}` objects.
    pub recent_events: Vec<Value>,
    /// Trailing streamed response text.
    pub streamed_text: String,
}

/// Replacement permitted once a stalled attempt has been proved stopped.
#[derive(Debug, Clone, PartialEq)]
pub enum StallReplacement {
    /// Dispatch the standard prompt again.
    Rerun {
        /// One-based index in the restart cap shared with handovers.
        restart_index: u32,
    },
    /// Dispatch a fresh backend session with a handover prompt.
    Handover {
        /// One-based index in the restart cap shared with reruns.
        restart_index: u32,
        /// Consecutive unanswered nudges sent to the stalled attempt.
        nudges: u32,
        /// Partial state which must already be redacted by the producer.
        evidence: Box<HandoverEvidence>,
    },
}

impl StallReplacement {
    /// Canonical durable settlement reason, parsed again on resume.
    #[must_use]
    pub fn failure_reason(&self) -> String {
        match self {
            Self::Rerun { restart_index } => format!(
                "stall_recovery:rerun:restart={restart_index}; attempt stalled; triggering rerun"
            ),
            Self::Handover {
                restart_index,
                nudges,
                ..
            } => format!(
                "stall_recovery:handover:restart={restart_index}:nudges={nudges}; attempt stalled after {nudges} nudges; triggering handover restart"
            ),
        }
    }
}

fn utf8_head_within(text: &str, max_bytes: usize) -> &str {
    let mut end = text.len().min(max_bytes);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

struct CaptureState {
    events: VecDeque<Value>,
    /// Redacts across delta boundaries before any text is truncated.
    stream: StreamingRedactor,
    text: String,
}

/// Collects redacted evidence while one attempt is running.
pub(crate) struct EvidenceCapture {
    redactor: Redactor,
    state: Mutex<CaptureState>,
}

impl EvidenceCapture {
    pub(crate) fn new(redactor: Redactor) -> Self {
        let state = Mutex::new(CaptureState {
            events: VecDeque::new(),
            stream: redactor.stream(),
            text: String::new(),
        });
        Self { redactor, state }
    }

    /// Redaction always precedes truncation so no partial secret survives a bound.
    fn entry(&self, event: &ObservedBackendEvent) -> Value {
        let kind = self.redactor.redact_str(&event.kind);
        let mut entry = json!({
            "kind": utf8_head_within(&kind, HANDOVER_EVENT_KIND_BYTES),
            "observedAt": event.observed_at.to_rfc3339(),
        });
        if !event.payload.is_null() {
            let text = match self.redactor.redact_json(&event.payload) {
                Value::String(text) => text,
                other => self.redactor.redact_str(&other.to_string()),
            };
            entry["payload"] = utf8_head_within(&text, HANDOVER_EVENT_PAYLOAD_BYTES).into();
        }
        entry
    }

    pub(crate) fn record(&self, event: &ObservedBackendEvent) {
        if event.is_heartbeat {
            return;
        }
        let entry = self.entry(event);
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        state.events.push_back(entry);
        while state.events.len() > HANDOVER_EVENT_COUNT {
            state.events.pop_front();
        }
        if let Some(delta) = &event.streamed_text_delta {
            let redacted = state.stream.push(delta);
            state.text.push_str(&redacted);
            if state.text.len() > HANDOVER_EVIDENCE_BYTES * 2 {
                state.text = utf8_tail_within(&state.text, HANDOVER_EVIDENCE_BYTES).to_owned();
            }
        }
    }

    /// Drain the evidence once the attempt has stopped producing events.
    pub(crate) fn finish(&self) -> HandoverEvidence {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let stream = std::mem::replace(&mut state.stream, self.redactor.stream());
        let mut text = std::mem::take(&mut state.text);
        text.push_str(&stream.finish());
        HandoverEvidence {
            recent_events: std::mem::take(&mut state.events).into(),
            streamed_text: utf8_tail_within(&text, HANDOVER_EVIDENCE_BYTES).to_owned(),
        }
    }
}

/// Adds evidence capture without delaying synchronous ingress publication.
pub(crate) struct CapturingEventSink {
    pub(crate) inner: ReceiptedAttemptEventSink,
    pub(crate) capture: Option<Arc<EvidenceCapture>>,
}

impl AttemptEventSink for CapturingEventSink {
    fn on_event(&self, event: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
        self.inner.publish_ingress(&event);
        if let Some(capture) = &self.capture {
            capture.record(&event);
        }
        self.inner.deliver(event)
    }
    fn request<'a>(
        &'a self,
        id: String,
        interaction: crate::library_events::Interaction,
    ) -> AdapterFuture<'a, Value> {
        self.inner.request(id, interaction)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Utc;

    fn event(kind: &str, delta: Option<&str>, payload: Value) -> ObservedBackendEvent {
        ObservedBackendEvent {
            kind: kind.into(),
            is_heartbeat: false,
            backend_session_id: None,
            streamed_text_delta: delta.map(str::to_owned),
            payload,
            observed_at: Utc::now(),
        }
    }

    #[test]
    fn capture_keeps_a_bounded_non_heartbeat_tail() {
        let capture = EvidenceCapture::new(Redactor::new());
        for index in 0..30 {
            capture.record(&event(
                &format!("event-{index}"),
                Some(&"漢".repeat(500)),
                json!("é".repeat(600)),
            ));
        }
        let mut heartbeat = event("heartbeat", Some("ignored"), Value::Null);
        heartbeat.is_heartbeat = true;
        capture.record(&heartbeat);
        let evidence = capture.finish();
        assert_eq!(evidence.recent_events.len(), HANDOVER_EVENT_COUNT);
        assert_eq!(evidence.recent_events[0]["kind"], "event-10");
        for entry in &evidence.recent_events {
            let payload = entry["payload"].as_str().unwrap_or_default();
            assert!(!payload.is_empty() && payload.len() <= HANDOVER_EVENT_PAYLOAD_BYTES);
            let observed = entry["observedAt"].as_str().unwrap_or_default();
            assert!(chrono::DateTime::parse_from_rfc3339(observed).is_ok());
        }
        assert!(evidence.streamed_text.len() <= HANDOVER_EVIDENCE_BYTES);
        assert!(evidence.streamed_text.chars().all(|ch| ch == '漢'));
    }

    #[test]
    fn capture_redacts_split_deltas_payloads_and_sensitive_keys() {
        let mut redactor = Redactor::new();
        redactor.register_secret("registered-secret");
        let capture = EvidenceCapture::new(redactor);
        let long = format!("{}registered-secret", "x".repeat(500));
        capture.record(&event("a", Some("before registered-"), json!(long)));
        capture.record(&event(
            "b",
            Some("secret after"),
            json!({"token": "unregistered", "note": "registered-secret"}),
        ));
        let evidence = capture.finish();
        assert_eq!(evidence.streamed_text, "before [REDACTED] after");
        let serialized = Value::from(evidence.recent_events).to_string();
        assert!(!serialized.contains("registered-"));
        assert!(!serialized.contains("unregistered"));
    }

    #[test]
    fn canonical_reasons_name_action_restart_and_nudges() {
        assert_eq!(
            StallReplacement::Rerun { restart_index: 2 }.failure_reason(),
            "stall_recovery:rerun:restart=2; attempt stalled; triggering rerun"
        );
        let handover = StallReplacement::Handover {
            restart_index: 1,
            nudges: 3,
            evidence: Box::default(),
        };
        assert_eq!(
            handover.failure_reason(),
            "stall_recovery:handover:restart=1:nudges=3; attempt stalled after 3 nudges; triggering handover restart"
        );
    }
}
