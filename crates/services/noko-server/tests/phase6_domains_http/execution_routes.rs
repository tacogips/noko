use super::*;
use noko_clock::{Clock, SystemClock};
use noko_graphql::GraphqlProviderBundle;
use noko_runner::{
    dispatch::{
        BackendEventReceipt, ObservedBackendEvent,
        driver::{DispatchDriver, DispatchNode},
    },
    runner::{
        dispatch::{MonitoredDriver, MonitoredOutput},
        execution::StagedStepOutput,
    },
};
use noko_session::{
    AdapterFuture, Attachment, AttachmentProjector, MessageDeliveryKind, MessageLifecycleStatus,
    ProjectedAttachment, ProjectionError, SessionId, SessionSnapshot, StepExecution,
};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
};
use std::collections::BTreeMap;

struct Output;
impl MonitoredOutput for Output {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: json!({}),
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        if step.step.id.as_str() == "start" {
            Ok(Some(StepId::new("wait").unwrap()))
        } else {
            Ok(None)
        }
    }
}
struct Projector;
impl AttachmentProjector for Projector {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}
struct Receipt;
impl BackendEventReceipt for Receipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        unreachable!()
    }
}
struct Factory(Arc<dyn Clock>);
impl ExecutionFactory for Factory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        if name != "trusted" || instance.is_some() {
            return Err(ExecutionRejection {
                code: "NOT_FOUND".into(),
                message: "Unknown workflow".into(),
            });
        }
        Ok(TrustedWorkflow {
            name: "trusted".into(),
            definition: WorkflowDefinition::materialize(serde_json::from_value(json!({
                "id":"fixture", "nodes":[{"id":"start","kind":"projection"},{"id":"wait","kind":"sleep"}],
                "transitions":[
                    {"fromStepId":"start","target":{"kind":"local","toStepId":"wait","label":"primary"}},
                    {"fromStepId":"start","target":{"kind":"local","toStepId":"wait","label":"secondary"}}
                ]
            })).unwrap()).unwrap(),
            payloads: NodePayloads::new(), catalog: PluginCatalog::default(), actions: vec![], max_loop_iterations: 0,
        })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let output: Arc<dyn MonitoredOutput> = Arc::new(Output);
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes: BTreeMap::from([
                (NodeId::new("start").unwrap(), DispatchNode::Projection),
                (
                    NodeId::new("wait").unwrap(),
                    DispatchNode::Sleep {
                        deadline: self.0.now(),
                    },
                ),
            ]),
            monitored: Arc::new(MonitoredDriver {
                nodes: BTreeMap::new(),
                clock: self.0.clone(),
                receipt: Arc::new(Receipt),
                observer: None,
                follow_up: None,
                workspace_probe: None,
                output: output.clone(),
            }),
            output,
            clock: self.0.clone(),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(Projector),
            distributed: None,
        })
    }
}

#[tokio::test]
async fn full_application_routes_local_execution_and_enforces_owner() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let execution = Arc::new(
        SqliteExecutionProvider::new(store.clone(), Arc::new(Factory(clock.clone())), clock)
            .with_local_routes(),
    );
    let domains = Arc::new(full_profiles::Domains::default());
    let graph = Arc::new(GraphqlSchema::with_full_providers(
        HostSurfaceProfile::ServeBrowser,
        GraphqlProviderBundle {
            registry: Arc::new(Registry::default()),
            plugins: Arc::new(GraphPlugin::default()),
            routines: Arc::new(RoutineProvider::new(
                store.clone(),
                root.join("events"),
                root.to_str().unwrap().to_owned(),
                None,
                None,
            )),
            definition: Arc::new(DefinitionProvider::new(
                store.clone(),
                Arc::new(Authority(Mutex::new(vec![]))),
            )),
            handover: Arc::new(Provider::default()),
            execution,
            console: Arc::new(Console),
            configuration: Arc::new(Config),
            ask: domains.clone(),
            bots: domains.clone(),
            providers: domains,
        },
        false,
    ));
    let app = Arc::new(HttpApplication::new(
        ServerAdmission {
            authority: "localhost".into(),
            origin: "http://localhost".into(),
            csrf_token: b"csrf".to_vec(),
            anonymous_scope: Some(Scope::Read),
        },
        graph,
        Arc::new(Sources),
        ServerIdentity::new(uuid::Uuid::new_v4(), "Fixture").unwrap(),
    ));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let stop = CancellationToken::new();
    let server = tokio::spawn(serve(
        listener,
        app,
        ConnectionLimits::default(),
        stop.clone(),
    ));
    let (status, response) = post(address, "Authorization: Bearer operate\r\n", "mutation { executeWorkflow(input: {workflowName: \"trusted\", runtimeVariables: {primary: true, secondary: false, answer: 42}, maxSteps: 2}) { sessionId status } }").await;
    assert_eq!(status, 200);
    assert!(response.get("errors").is_none(), "{response}");
    assert_eq!(response["data"]["executeWorkflow"]["status"], "completed");
    let id = SessionId::new(
        response["data"]["executeWorkflow"]["sessionId"]
            .as_str()
            .unwrap(),
    )
    .unwrap();
    let query = format!(
        "{{ workflowExecution(workflowExecutionId: \"{}\") {{ session {{ sessionId transitions {{ when }} }} }} }}",
        id.as_str()
    );
    let (status, owner) = post(address, "Authorization: Bearer read\r\n", &query).await;
    assert_eq!(status, 200);
    assert!(owner.get("errors").is_none(), "{owner}");
    assert_eq!(
        owner["data"]["workflowExecution"]["session"]["sessionId"],
        id.as_str()
    );
    assert_eq!(
        owner["data"]["workflowExecution"]["session"]["transitions"],
        json!([{"when":"primary"},{"when":null}])
    );
    let browser =
        "Origin: http://localhost\r\nX-Noko-CSRF: csrf\r\nCookie: noko_session=fixture\r\n";
    let (status, other) = post(address, browser, &query).await;
    assert_eq!(status, 200);
    assert!(other.get("errors").is_none(), "{other}");
    assert_eq!(other["data"]["workflowExecution"], Value::Null);
    let reopened = SqliteStore::from_database(schema::open(&root).unwrap());
    assert!(
        reopened
            .load_owned_snapshot(&id, "browser")
            .unwrap()
            .is_none()
    );
    let (_, snapshot) = reopened
        .load_owned_snapshot(&id, "fixture")
        .unwrap()
        .unwrap();
    assert_eq!(snapshot.messages.len(), 1);
    let message = &snapshot.messages[0];
    assert_eq!(
        message.communication_id.as_str(),
        format!("local-route-{}", snapshot.executions[0].execution_id)
    );
    assert_eq!(message.delivery_kind, MessageDeliveryKind::Direct);
    assert_eq!(message.lifecycle_status, MessageLifecycleStatus::Delivered);
    assert_eq!(message.from_step_id.as_str(), "start");
    assert_eq!(message.to_step_id.as_str(), "wait");
    assert_eq!(
        message.source_step_execution_id,
        snapshot.executions[0].execution_id
    );
    assert_eq!(
        message.payload,
        json!({"primary":true,"secondary":false,"answer":42,"_rielaInput":{"communicationIds":[],"messages":[],"sourceStepIds":[],"stepId":"start","workflowExecutionId":id.as_str()}})
    );
    stop.cancel();
    server.await.unwrap().unwrap();
}
