//! Admission of mixed external-fanout and cross-workflow graphs.
use super::*;
use std::collections::BTreeMap;

struct Graph {
    definitions: BTreeMap<&'static str, WorkflowDefinition>,
    catalog: PluginCatalog,
}
impl ExternalCalleeResolver for Graph {
    fn resolve(
        &self,
        request: &CalleeRequest<'_>,
    ) -> Result<CalleeDefinition, CalleeResolutionError> {
        Ok(CalleeDefinition {
            definition: self
                .definitions
                .get(request.callee_workflow_id.as_str())
                .cloned()
                .ok_or(CalleeResolutionError::Unknown)?,
            payloads: NodePayloads::new(),
            authority: "test".into(),
        })
    }
    fn validation_context(&self) -> ValidationContext<'_> {
        ValidationContext {
            catalog: &self.catalog,
            actions: &[],
        }
    }
    fn driver(
        &self,
        _: &crate::preflight::ValidatedRun,
        _: &NodePayloads,
    ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError> {
        Ok(Arc::new(Driver))
    }
}

fn leaf(id: &str) -> WorkflowDefinition {
    definition(json!({"id": id, "nodes": [{"id":"entry","kind":"agent"}]}))
}
fn calling(id: &str, callee: &str) -> WorkflowDefinition {
    definition(json!({"id": id, "nodes": [{"id":"entry","kind":"agent"}],
        "transitions":[{"fromStepId":"entry","target":{"kind":"crossWorkflow",
            "workflowId":callee,"entryStepId":"entry","resumeStepId":"entry"}}]}))
}
fn fanning(id: &str, callee: &str) -> WorkflowDefinition {
    definition(json!({"id": id,
        "nodes":[{"id":"entry","kind":"agent"},{"id":"join","kind":"agent"}],
        "transitions":[{"fromStepId":"entry","target":{"kind":"fanout","targetStepId":"entry",
            "joinStepId":"join","externalWorkflowId":callee,
            "fanoutDecl":{"groupId":"g","itemsFrom":"/items","branches":[]}}}]}))
}
/// Valid as authored data, refused by callee preflight.
fn broken(id: &str) -> WorkflowDefinition {
    definition(json!({"id": id, "nodes": [{"id":"entry","kind":"agent"}],
        "transitions":[{"fromStepId":"entry","target":{"kind":"local","toStepId":"ghost"}}]}))
}

async fn start(
    root: &WorkflowDefinition,
    callees: Vec<(&'static str, WorkflowDefinition)>,
) -> (Result<(), SequentialRunError>, SequentialRunError, bool) {
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = || PreflightRequest {
        definition: root.clone(),
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: None,
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: true,
    };
    let driver = WithExternalCallees {
        inner: Driver,
        resolver: Arc::new(Graph {
            definitions: callees.into_iter().collect(),
            catalog: PluginCatalog::default(),
        }),
    };
    let store = MemStore::new();
    let session = SessionId::new("graph-root").unwrap();
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(FakeClock::new(chrono::Utc::now())),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let runner = WorkflowRunner::default();
    let validated = runner.prepare(request(), &context).unwrap();
    let admitted = admit_entry(&runner, &validated.workflow, &runtime);
    // A rejected graph must refuse the run before a session or a step.
    let run = runner.run_sequential(request(), &context, session.clone(), &runtime);
    let error = match admitted {
        Ok(()) => SequentialRunError::MissingStep,
        Err(_) => run.await.expect_err("the run must be refused"),
    };
    let absent = matches!(store.load(&session), Err(StoreError::NotFound));
    (admitted, error, absent)
}

fn message(error: &SequentialRunError) -> String {
    match error {
        SequentialRunError::Step(failure) => failure.message.clone(),
        other => panic!("unexpected error: {other:?}"),
    }
}

async fn assert_deepest_rejected(
    root: WorkflowDefinition,
    callees: Vec<(&'static str, WorkflowDefinition)>,
) {
    let (admitted, error, absent) = start(&root, callees).await;
    let admitted = admitted.expect_err("the deepest callee fails preflight");
    for text in [message(&admitted), message(&error)] {
        assert!(text.contains("external_callee_preflight"), "{text}");
        assert!(text.contains("'c'"), "{text}");
    }
    assert!(absent);
}

#[tokio::test]
async fn external_fanout_then_two_calls_rejects_a_failing_deepest_callee() {
    assert_deepest_rejected(
        fanning("root", "a"),
        vec![
            ("a", calling("a", "b")),
            ("b", calling("b", "c")),
            ("c", broken("c")),
        ],
    )
    .await;
}

#[tokio::test]
async fn three_calls_reject_a_failing_deepest_callee() {
    assert_deepest_rejected(
        calling("root", "a"),
        vec![
            ("a", calling("a", "b")),
            ("b", calling("b", "c")),
            ("c", broken("c")),
        ],
    )
    .await;
}

#[tokio::test]
async fn a_call_then_external_fanout_then_call_rejects_a_failing_deepest_callee() {
    assert_deepest_rejected(
        calling("root", "a"),
        vec![
            ("a", fanning("a", "b")),
            ("b", calling("b", "c")),
            ("c", broken("c")),
        ],
    )
    .await;
}

#[tokio::test]
async fn call_cycles_behind_an_external_fanout_terminate() {
    let (admitted, _, _) = start(
        &fanning("root", "a"),
        vec![("a", calling("a", "b")), ("b", calling("b", "a"))],
    )
    .await;
    admitted.unwrap();
}

#[tokio::test]
async fn mixed_cycles_terminate() {
    let (admitted, _, _) = start(
        &calling("root", "a"),
        vec![("a", fanning("a", "b")), ("b", calling("b", "a"))],
    )
    .await;
    admitted.unwrap();
}

#[tokio::test]
async fn an_external_fanout_cycle_is_still_refused() {
    let (admitted, _, absent) = start(
        &fanning("root", "a"),
        vec![("a", fanning("a", "b")), ("b", fanning("b", "a"))],
    )
    .await;
    assert_eq!(message(&admitted.unwrap_err()), "external_callee_cycle");
    assert!(absent);
}

#[tokio::test]
async fn calls_past_the_dispatch_depth_are_not_followed() {
    const IDS: [&str; 9] = ["w0", "w1", "w2", "w3", "w4", "w5", "w6", "w7", "w8"];
    let mut callees: Vec<_> = (0..8)
        .map(|index| (IDS[index], calling(IDS[index], IDS[index + 1])))
        .collect();
    // `w8` would be the ninth hop; the runner never dispatches it.
    callees.push((IDS[8], broken(IDS[8])));
    let (admitted, _, _) = start(&calling("root", "w0"), callees).await;
    admitted.unwrap();
    let (admitted, _, _) = start(&calling("root", "a"), vec![("a", leaf("a"))]).await;
    admitted.unwrap();
}
