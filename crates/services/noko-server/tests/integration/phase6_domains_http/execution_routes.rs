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
        if !["trusted", "cyclic"].contains(&name) || instance.is_some() {
            return Err(ExecutionRejection {
                code: "NOT_FOUND".into(),
                message: "Unknown workflow".into(),
            });
        }
        if name == "cyclic" {
            return Ok(TrustedWorkflow {
                name: name.into(),
                definition: WorkflowDefinition::materialize(serde_json::from_value(json!({
                    "id":"cycle", "nodes":[{"id":"start","kind":"projection"}],
                    "transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"start"}}]
                })).unwrap()).unwrap(),
                payloads: NodePayloads::new(), catalog: PluginCatalog::default(), actions: vec![], max_loop_iterations: 3,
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
            ])
            .into_iter()
            .filter(|(id, _)| {
                workflow
                    .definition
                    .authored()
                    .nodes
                    .iter()
                    .any(|n| &n.id == id)
            })
            .collect(),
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
    for (arguments, count) in [
        ("", 4),
        (", maxLoopIterations: 1", 2),
        (", maxLoopIterations: 1, maxSteps: 5", 5),
        (", maxSteps: 1", 1),
    ] {
        let mutation = format!(
            "mutation {{ executeWorkflow(input: {{workflowName: \"cyclic\"{arguments}}}) {{ sessionId status exitCode }} }}"
        );
        let (_, response) = post(address, "Authorization: Bearer operate\r\n", &mutation).await;
        assert!(response.get("errors").is_none(), "{response}");
        let result = &response["data"]["executeWorkflow"];
        assert_eq!(result["status"], "failed");
        assert_ne!(result["exitCode"], 0);
        let id = SessionId::new(result["sessionId"].as_str().unwrap()).unwrap();
        let (_, snapshot) = reopened
            .load_owned_snapshot(&id, "fixture")
            .unwrap()
            .unwrap();
        assert_eq!(snapshot.executions.len(), count);
        assert_eq!(snapshot.messages.len(), count);
        assert!(format!("{:?}", snapshot.failure_kind).contains("MaxStepsExceeded"));
        assert_eq!(
            snapshot.metadata["_nokoRecoveryWitness"]["maxLoopIterations"],
            if arguments.contains("maxLoopIterations") {
                1
            } else {
                3
            }
        );
    }
    let (_, invalid) = post(address, "Authorization: Bearer operate\r\n", "mutation { executeWorkflow(input: {workflowName: \"cyclic\", maxLoopIterations: 0}) { sessionId } }").await;
    assert!(invalid.get("errors").is_some(), "{invalid}");
    stop.cancel();
    server.await.unwrap().unwrap();
}

struct InstanceFactory(Factory);
impl ExecutionFactory for InstanceFactory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        if instance.is_some_and(|identity| identity != "alpha") {
            return Err(ExecutionRejection {
                code: "NOT_FOUND".into(),
                message: "Unknown instance".into(),
            });
        }
        self.0.resolve(name, None)
    }

    fn resolve_with_instance_digest(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<(TrustedWorkflow, Option<String>), ExecutionRejection> {
        Ok((
            self.resolve(name, instance)?,
            instance.map(|_| "a".repeat(64)),
        ))
    }

    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.0.driver(workflow, payloads)
    }
}

#[tokio::test]
async fn api_key_http_instance_recovery_is_denied_by_local_trust_gate() {
    use noko_server::{
        HostPrincipalSources,
        api_keys::{ApiKeyIssue, ApiKeyStore, KeyPurpose},
    };
    use noko_session::{SessionStatus, SessionStore};
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let locks = Arc::new(noko_graphql::execution::SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let execution = Arc::new(
        SqliteExecutionProvider::new(
            store.clone(),
            Arc::new(InstanceFactory(Factory(clock.clone()))),
            clock.clone(),
        )
        .with_local_routes()
        .with_execution_locks(locks),
    );
    let keys = Arc::new(ApiKeyStore::new(&root).unwrap());
    let key = keys
        .issue(
            ApiKeyIssue {
                name: "instance recovery fixture".into(),
                purpose: KeyPurpose::Client,
                worker_id: None,
                scope: Scope::Operate,
                expires_at: None,
            },
            clock.now(),
        )
        .unwrap();
    let principals = Arc::new(HostPrincipalSources::new(
        noko_plugin::invocation::PluginInvocationRegistry::new(),
        keys,
        clock,
        std::time::Instant::now,
    ));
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
            providers: Arc::new(full_profiles::Domains::default()),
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
        principals,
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
    let auth = format!("Authorization: Bearer {}\r\n", key.token.as_str());
    let (_, launched) = post(address, &auth, "mutation { executeWorkflow(input: {workflowName: \"trusted\", instanceIdentity: \"alpha\"}) { sessionId status } }").await;
    assert!(launched.get("errors").is_none(), "{launched}");
    let id = SessionId::new(
        launched["data"]["executeWorkflow"]["sessionId"]
            .as_str()
            .unwrap(),
    )
    .unwrap();
    let mut snapshot = store.load(&id).unwrap();
    snapshot.status = SessionStatus::Running;
    snapshot.current_step_id = Some(StepId::new("wait").unwrap());
    snapshot.executions.truncate(1);
    snapshot.messages.clear();
    store.save(&snapshot).unwrap();
    let query = format!(
        "mutation {{ resumeSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}) {{ sessionId status }} }}",
        id.as_str()
    );
    let (_, response) = post(address, &auth, &query).await;
    assert_eq!(
        response["errors"][0]["extensions"]["code"], "scope_insufficient",
        "{response}"
    );
    assert_eq!(store.load(&id).unwrap(), snapshot);
    stop.cancel();
    server.await.unwrap().unwrap();
}
