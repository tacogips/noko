use super::*;
use std::{task::Poll, time::Duration};

struct LoopDriver(AtomicUsize);

impl StepExecutionDriver for LoopDriver {
    fn supports_step_timeout(&self, _: &ValidatedStep) -> bool {
        true
    }
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {
            Ok(StagedStepOutput {
                accepted_output: json!({}),
                pending_route_publication: json!({}),
            })
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(Some(StepId::new("n").unwrap()))
    }
}

fn authored_definition(input: serde_json::Value) -> WorkflowDefinition {
    let source =
        noko_workflow::validate::validate_authored_bytes(&serde_json::to_vec(&input).unwrap())
            .unwrap();
    WorkflowDefinition::materialize(source).unwrap()
}

async fn assert_loop_limit(input: serde_json::Value, expected_dispatches: usize) {
    let store = MemStore::new();
    let driver = LoopDriver(AtomicUsize::new(0));
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(FakeClock::new(chrono::Utc::now())),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let mut req = request(&payloads, false, None);
    req.definition = authored_definition(input);
    let result = WorkflowRunner::default()
        .run_sequential(
            req,
            &context,
            SessionId::new("loop-limit").unwrap(),
            &runtime,
        )
        .await
        .unwrap();
    assert_eq!(result.failure_kind, Some(FailureKind::MaxStepsExceeded));
    assert_eq!(driver.0.load(Ordering::SeqCst), expected_dispatches);
}

#[tokio::test]
async fn root_loop_limit_stops_real_runner() {
    assert_loop_limit(json!({"id":"demo", "maxLoopIterations":2, "nodes":[{"id":"n", "kind":"agent"}], "transitions":[{"fromStepId":"n", "target":{"kind":"local", "toStepId":"n"}}]}), 3).await;
}

#[tokio::test]
async fn defaults_loop_limit_stops_real_runner() {
    assert_loop_limit(json!({"id":"demo", "defaults":{"maxLoopIterations":3}, "nodes":[{"id":"n", "kind":"agent"}], "transitions":[{"fromStepId":"n", "target":{"kind":"local", "toStepId":"n"}}]}), 4).await;
}

async fn assert_authored_timeout(defaults: serde_json::Value) {
    let store = MemStore::new();
    let driver = CooperativeTimeoutDriver(AtomicBool::new(false));
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let runtime = SequentialRun {
        store: &store,
        clock: clock.clone(),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let mut req = request(&payloads, false, None);
    req.definition = authored_definition(
        json!({"id":"demo", "defaults":defaults, "nodes":[{"id":"n", "kind":"agent"}]}),
    );
    let session = SessionId::new("authored-timeout").unwrap();
    let runner = WorkflowRunner::default();
    let mut run = Box::pin(runner.run_sequential(req, &context, session.clone(), &runtime));
    std::future::poll_fn(|cx| {
        assert!(run.as_mut().poll(cx).is_pending());
        Poll::Ready(())
    })
    .await;
    assert_eq!(clock.pending_waiters(), 1);
    clock.advance(Duration::from_millis(44));
    std::future::poll_fn(|cx| {
        assert!(run.as_mut().poll(cx).is_pending());
        Poll::Ready(())
    })
    .await;
    clock.advance(Duration::from_millis(1));
    assert!(matches!(
        run.await,
        Err(SequentialRunError::Step(StepFailure {
            kind: FailureKind::NodeTimeout,
            ..
        }))
    ));
    assert!(driver.0.load(Ordering::SeqCst));
    let saved = store.load(&session).unwrap();
    assert_eq!(saved.failure_kind, Some(FailureKind::NodeTimeout));
}

#[tokio::test]
async fn defaults_node_timeout_cancels_hanging_driver_with_fake_clock() {
    assert_authored_timeout(json!({"nodeTimeoutMs":45})).await;
}

#[tokio::test]
async fn native_defaults_timeout_cancels_hanging_driver() {
    assert_authored_timeout(json!({"timeoutMs":45})).await;
}
