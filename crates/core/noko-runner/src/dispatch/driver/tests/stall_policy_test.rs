use super::*;
use noko_workflow::model::policy::ResolvedStallPolicy;
use std::sync::Mutex;

#[derive(Default)]
struct Capture(Mutex<Option<ResolvedStallPolicy>>);
impl StepExecutionDriver for Capture {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        unreachable!()
    }
    fn execute_with_stall_policy<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
        _: Option<&'a dyn MonitoredOutput>,
        policy: &'a ResolvedStallPolicy,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        *self.0.lock().unwrap() = Some(policy.clone());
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
        unreachable!()
    }
}

#[tokio::test]
async fn dispatch_binds_mapped_step_watchdog() {
    let source = serde_json::from_value(json!({"id":"demo","defaults":{"supervision":{"monitorIntervalMs":5001,"stallTimeoutMs":20001}},"nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"s","nodeId":"n","stallTimeoutMs":10001}]})).unwrap();
    let definition = WorkflowDefinition::materialize(source).unwrap();
    let catalog = PluginCatalog::default();
    let workflow = Arc::new(
        DefaultValidator
            .validate(
                definition,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &[],
                },
            )
            .unwrap(),
    );
    let capture = Arc::new(Capture::default());
    let driver = DispatchDriver {
        workflow: workflow.clone(),
        nodes: BTreeMap::from([(NodeId::new("n").unwrap(), DispatchNode::Monitored)]),
        monitored: capture.clone(),
        output: Arc::new(PluginFixture),
        clock: Arc::new(SystemClock),
        plugin_resolver: None,
        plugin_executor: None,
        projector: Arc::new(PluginFixture),
        distributed: None,
    };
    driver
        .execute_and_validate(
            &workflow.steps[0],
            &snapshot(&workflow),
            &ExecutionId::new("e").unwrap(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    let policy = capture.0.lock().unwrap();
    let policy = policy.as_ref().unwrap();
    assert!(policy.enabled);
    assert_eq!(policy.stall_threshold_seconds, 11);
}
