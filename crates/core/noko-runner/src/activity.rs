//! Ordered activity callbacks for a single step attempt.

use std::sync::Arc;

use noko_session::{AdapterError, AdapterFuture, RunEvent, StepExecution};
use tokio::sync::Mutex;

use crate::dispatch::{BackendEventObserver, ObservedBackendEvent};

/// Persists the step before any activity event is emitted.
pub trait ActivityExecutionStore: Send + Sync {
    fn record<'a>(&'a self, execution: &'a StepExecution) -> AdapterFuture<'a, ()>;
}

/// Host activity consumer for one step attempt.
pub trait ActivityRecorder: Send + Sync {
    fn step_started<'a>(&'a self, execution: &'a StepExecution) -> AdapterFuture<'a, ()>;
    fn backend_event<'a>(&'a self, event: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()>;
    fn settle<'a>(&'a self, reason: &'a str, status: &'a str) -> AdapterFuture<'a, ()>;
}

/// Emits run events after the corresponding activity stage.
pub trait ActivityRunEvents: Send + Sync {
    fn emit(&self, event: RunEvent) -> Result<(), AdapterError>;
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    Initial,
    Started,
    Finished,
}

/// Serializes activity callbacks and allows at most one settle invocation.
pub struct ActivityThread {
    pub store: Arc<dyn ActivityExecutionStore>,
    pub recorder: Arc<dyn ActivityRecorder>,
    pub events: Arc<dyn ActivityRunEvents>,
    phase: Mutex<Phase>,
}

impl ActivityThread {
    #[must_use]
    pub fn new(
        store: Arc<dyn ActivityExecutionStore>,
        recorder: Arc<dyn ActivityRecorder>,
        events: Arc<dyn ActivityRunEvents>,
    ) -> Self {
        Self {
            store,
            recorder,
            events,
            phase: Mutex::new(Phase::Initial),
        }
    }

    /// Persist, start activity, and then publish the run event exactly in that order.
    pub async fn start(&self, execution: &StepExecution) -> Result<(), AdapterError> {
        let mut phase = self.phase.lock().await;
        if *phase != Phase::Initial {
            return Err(AdapterError("activity already started or closed".into()));
        }
        // A failed callback may have had external effects; never replay startup implicitly.
        *phase = Phase::Finished;
        self.store.record(execution).await?;
        self.recorder.step_started(execution).await?;
        self.events.emit(RunEvent::StepStarted)?;
        *phase = Phase::Started;
        Ok(())
    }

    /// Close the activity; repeated calls do not reissue the callback.
    pub async fn settle(&self, reason: &str, status: &str) -> Result<(), AdapterError> {
        let mut phase = self.phase.lock().await;
        if *phase != Phase::Started {
            return Err(AdapterError("activity is not active".into()));
        }
        *phase = Phase::Finished;
        self.recorder.settle(reason, status).await
    }
}

/// Called by ReceiptedAttemptEventSink only after durable receipt succeeds.
impl BackendEventObserver for ActivityThread {
    fn forward<'a>(&'a self, event: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            let phase = self.phase.lock().await;
            if *phase != Phase::Started {
                return Err(AdapterError("activity is not active".into()));
            }
            self.recorder.backend_event(event).await?;
            self.events.emit(RunEvent::BackendEvent)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_session::{ExecutionId, ExecutionStatus};
    use noko_workflow::model::{NodeId, StepId};
    use serde_json::json;
    use std::sync::Mutex as StdMutex;

    #[derive(Default)]
    struct Log(StdMutex<Vec<&'static str>>);
    impl ActivityExecutionStore for Log {
        fn record<'a>(&'a self, _: &'a StepExecution) -> AdapterFuture<'a, ()> {
            Box::pin(async move {
                self.0.lock().unwrap().push("record");
                Ok(())
            })
        }
    }
    impl ActivityRecorder for Log {
        fn step_started<'a>(&'a self, _: &'a StepExecution) -> AdapterFuture<'a, ()> {
            Box::pin(async move {
                self.0.lock().unwrap().push("start");
                Ok(())
            })
        }
        fn backend_event<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
            Box::pin(async move {
                self.0.lock().unwrap().push("backend");
                Ok(())
            })
        }
        fn settle<'a>(&'a self, _: &'a str, _: &'a str) -> AdapterFuture<'a, ()> {
            Box::pin(async move {
                self.0.lock().unwrap().push("settle");
                Ok(())
            })
        }
    }
    impl ActivityRunEvents for Log {
        fn emit(&self, event: RunEvent) -> Result<(), AdapterError> {
            self.0.lock().unwrap().push(match event {
                RunEvent::StepStarted => "step_event",
                RunEvent::BackendEvent => "backend_event",
                _ => "other",
            });
            Ok(())
        }
    }
    fn execution() -> StepExecution {
        StepExecution {
            execution_id: ExecutionId::new("e").unwrap(),
            step_id: StepId::new("s").unwrap(),
            node_id: NodeId::new("n").unwrap(),
            attempt: 1,
            status: ExecutionStatus::Running,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: json!({}),
            accepted_output: None,
            output_digest: None,
            started_at: chrono::Utc::now(),
            completed_at: None,
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: json!({}),
        }
    }
    #[tokio::test]
    async fn ordered_start_receipted_forward_and_single_settle() {
        let log = Arc::new(Log::default());
        let thread = ActivityThread::new(log.clone(), log.clone(), log.clone());
        let event = ObservedBackendEvent {
            kind: "message".into(),
            is_heartbeat: false,
            backend_session_id: None,
            streamed_text_delta: None,
            payload: json!({}),
            observed_at: chrono::Utc::now(),
        };
        assert!(thread.forward(&event).await.is_err());
        thread.start(&execution()).await.unwrap();
        thread.forward(&event).await.unwrap();
        thread.settle("success", "completed").await.unwrap();
        assert!(thread.settle("success", "completed").await.is_err());
        assert_eq!(
            *log.0.lock().unwrap(),
            [
                "record",
                "start",
                "step_event",
                "backend",
                "backend_event",
                "settle"
            ]
        );
    }
}
