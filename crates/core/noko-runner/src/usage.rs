//! Token usage of one step attempt, taken from its `usage` backend events.
//!
//! Riela `1ef4e014` (`LoopCostAccumulator.swift`): each dimension is
//! last-value-wins within an attempt, only a reported total counts towards a
//! token budget, and an agent attempt without usage stays unknown.

use std::{
    future::Future,
    sync::{Arc, Mutex, PoisonError},
};

use noko_session::{AdapterFuture, StepExecution};
use serde_json::{Map, Value, json};

use crate::{
    dispatch::{AttemptEventSink, ObservedBackendEvent},
    library_events::Interaction,
};

/// [`ObservedBackendEvent::kind`] of a token usage report.
pub const USAGE_EVENT_KIND: &str = "usage";
/// Execution metadata key holding an agent attempt's usage.
pub const USAGE_METADATA_KEY: &str = "usage";

/// Token counts reported by one backend attempt.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct TokenUsage {
    pub input_tokens: Option<u64>,
    pub output_tokens: Option<u64>,
    pub total_tokens: Option<u64>,
}

impl TokenUsage {
    /// Apply one report; dimensions it does not carry are kept.
    pub fn merge(&mut self, report: &Value) {
        let token = |key: &str| report.get(key).and_then(Value::as_u64);
        self.input_tokens = token("input_tokens").or(self.input_tokens);
        self.output_tokens = token("output_tokens").or(self.output_tokens);
        self.total_tokens = token("total_tokens")
            .or_else(|| token("total_token_usage"))
            .or(self.total_tokens);
    }

    /// Whether any dimension was reported.
    #[must_use]
    pub fn is_reported(&self) -> bool {
        *self != Self::default()
    }

    fn metadata(&self) -> Value {
        if !self.is_reported() {
            return json!({"reported": false});
        }
        let mut object = Map::from_iter([("reported".to_owned(), json!(true))]);
        for (key, value) in [
            ("inputTokens", self.input_tokens),
            ("outputTokens", self.output_tokens),
            ("totalTokens", self.total_tokens),
        ] {
            if let Some(value) = value {
                object.insert(key.to_owned(), json!(value));
            }
        }
        Value::Object(object)
    }
}

#[derive(Debug, Default)]
struct State {
    /// Set once an agent backend was dispatched for the attempt.
    agent: bool,
    usage: TokenUsage,
}

/// Collector shared by the runner and the attempt's event sink.
#[derive(Debug, Default)]
pub(crate) struct AttemptUsage(Mutex<State>);

tokio::task_local! {
    // Scoped by the runner around one attempt, so that wrapping drivers need no
    // forwarding method for the collector to reach the monitored dispatch.
    static CURRENT: Arc<AttemptUsage>;
}

impl AttemptUsage {
    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Run one attempt with this collector in scope.
    pub(crate) async fn scope<F: Future>(self: Arc<Self>, attempt: F) -> F::Output {
        CURRENT.scope(self, attempt).await
    }

    /// Record the outcome on the settled execution.
    pub(crate) fn record(&self, execution: &mut StepExecution) {
        let state = self.state();
        if !state.agent {
            return;
        }
        execution.tokens = state
            .usage
            .total_tokens
            .map_or(0, |total| i64::try_from(total).unwrap_or(i64::MAX));
        if !execution.metadata.is_object() {
            execution.metadata = json!({});
        }
        execution.metadata[USAGE_METADATA_KEY] = state.usage.metadata();
    }
}

/// Observe usage reports of an agent attempt on their way to `inner`.
pub(crate) fn observe_agent(inner: Arc<dyn AttemptEventSink>) -> Arc<dyn AttemptEventSink> {
    let Ok(usage) = CURRENT.try_with(Arc::clone) else {
        return inner;
    };
    usage.state().agent = true;
    Arc::new(UsageSink { inner, usage })
}

struct UsageSink {
    inner: Arc<dyn AttemptEventSink>,
    usage: Arc<AttemptUsage>,
}

impl AttemptEventSink for UsageSink {
    fn on_event(&self, event: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
        if event.kind == USAGE_EVENT_KIND {
            self.usage.state().usage.merge(&event.payload);
        }
        self.inner.on_event(event)
    }

    fn request<'a>(&'a self, id: String, interaction: Interaction) -> AdapterFuture<'a, Value> {
        self.inner.request(id, interaction)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dimensions_are_last_value_wins_and_totals_are_never_derived() {
        let mut usage = TokenUsage::default();
        assert!(!usage.is_reported());
        usage.merge(&json!({"input_tokens": 3, "output_tokens": 4}));
        assert_eq!(usage.total_tokens, None);
        usage.merge(&json!({"total_token_usage": 9}));
        usage.merge(&json!({"input_tokens": 5, "total_tokens": 11}));
        assert_eq!(
            usage,
            TokenUsage {
                input_tokens: Some(5),
                output_tokens: Some(4),
                total_tokens: Some(11),
            }
        );
        assert_eq!(TokenUsage::default().metadata(), json!({"reported": false}));
    }
}
