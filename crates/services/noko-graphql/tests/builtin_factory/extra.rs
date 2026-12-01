use super::*;

struct RejectHost;
impl BuiltinDispatchHost for RejectHost {
    fn bind(
        &self,
        _: &ValidatedWorkflow,
    ) -> Result<OwnedWorkflowPluginAdapter, ExecutionRejection> {
        Err(ExecutionRejection {
            code: "HOST_CALLED".into(),
            message: "host called".into(),
        })
    }
}
struct PlacedBase(Arc<External>);
impl ExecutionFactory for PlacedBase {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        Base.resolve(name, instance)
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let mut driver = Base.driver(workflow, payloads)?;
        driver.plugin_resolver = Some(self.0.clone());
        driver.plugin_executor = Some(self.0.clone());
        let request = serde_json::from_value(json!({
            "executionKey":"run", "placement":{"target":{},"workspace":"workspace"},
            "nodeKind":{"kind":"plugin","pluginId":"noko/kv-get"}, "pluginId":"noko/kv-get",
            "preflightPluginTarget":null, "version":null,"integrityDigest":null,"input":{},"exports":[]
        })).unwrap();
        driver.nodes.insert(
            workflow.steps[0].step.node_id.clone(),
            DispatchNode::Placed {
                request: Box::new(request),
                deadline: None,
            },
        );
        Ok(driver)
    }
}
#[test]
fn placed_builtin_does_not_bind_local_host() {
    let trusted = Base.resolve("get", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .unwrap();
    let external = Arc::new(External(
        std::sync::atomic::AtomicUsize::new(0),
        std::sync::atomic::AtomicBool::new(false),
    ));
    let expected_resolver: Arc<dyn PluginResolver> = external.clone();
    let expected_executor: Arc<dyn PluginExecutor> = external.clone();
    let factory = BuiltinDispatchFactory::new(Arc::new(PlacedBase(external)), Arc::new(RejectHost));
    let driver = factory.driver(&workflow, &trusted.payloads).unwrap();
    assert!(matches!(
        driver.nodes.get(&workflow.steps[0].step.node_id),
        Some(DispatchNode::Placed { request, deadline: None })
            if request.execution_key == "run"
                && request.plugin_id.as_ref().unwrap().as_str() == "noko/kv-get"
    ));
    assert!(Arc::ptr_eq(
        driver.plugin_resolver.as_ref().unwrap(),
        &expected_resolver
    ));
    assert!(Arc::ptr_eq(
        driver.plugin_executor.as_ref().unwrap(),
        &expected_executor
    ));
}

#[derive(Default)]
struct Events(std::sync::Mutex<Vec<PluginExecutionEvent>>);
impl PluginEventSink for Events {
    fn emit<'a>(&'a self, event: PluginExecutionEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            self.0.lock().unwrap().push(event);
            Ok(())
        })
    }
}
#[tokio::test]
async fn genuine_external_and_mixed_workflows_and_forwarding() {
    use std::os::unix::fs::PermissionsExt;
    let root = std::env::temp_dir().join(format!("noko-builtin-mixed-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let external = Arc::new(External(
        std::sync::atomic::AtomicUsize::new(0),
        std::sync::atomic::AtomicBool::new(false),
    ));
    let base = Arc::new(ExternalBase(external.clone(), true));
    let external_factory = Arc::new(BuiltinDispatchFactory::new(
        base.clone(),
        Arc::new(RejectHost),
    ));
    let principal = ExecutionPrincipal {
        id: "owner".into(),
        locally_trusted: true,
        scope: Scope::Operate,
    };
    let provider =
        SqliteExecutionProvider::new(store.clone(), external_factory, Arc::new(SystemClock));
    let result = provider
        .execute_workflow(&principal, input("external-only"))
        .await
        .unwrap();
    let snapshot = store
        .load(&SessionId::new(&result.session_id).unwrap())
        .unwrap();
    assert_eq!(snapshot.executions.len(), 1);
    assert_eq!(
        snapshot.executions[0].accepted_output,
        Some(json!("workflow"))
    );
    let factory = Arc::new(BuiltinDispatchFactory::new(
        base.clone(),
        Arc::new(Host {
            root: root.clone(),
            store: store.clone(),
        }),
    ));
    let provider =
        SqliteExecutionProvider::new(store.clone(), factory.clone(), Arc::new(SystemClock));
    let result = provider
        .execute_workflow(&principal, input("mixed"))
        .await
        .unwrap();
    let snapshot = store
        .load(&SessionId::new(&result.session_id).unwrap())
        .unwrap();
    assert_eq!(snapshot.executions.len(), 2);
    assert_eq!(
        snapshot.executions[0].accepted_output,
        Some(json!("workflow"))
    );
    assert_eq!(
        snapshot.executions[1].accepted_output,
        Some(json!({"trusted":true}))
    );
    let trusted = base.resolve("mixed", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .unwrap();
    let driver = factory.driver(&workflow, &trusted.payloads).unwrap();
    let executor = driver.plugin_executor.unwrap();
    let target = workflow.steps[0].plugin_target.as_ref().unwrap();
    external.1.store(true, std::sync::atomic::Ordering::SeqCst);
    let request = PluginExecutionRequest {
        operation_id: "verify".into(),
        input: json!({"input":true}),
        attachments: vec![ProjectedAttachment {
            value: json!("attachment"),
        }],
        cancel: CancellationToken::new(),
    };
    request.cancel.cancel();
    executor.execute(target, &request).await.unwrap();
    let config = json!({"key":"authored"}).as_object().unwrap().clone();
    let authored = PluginAuthoredContext {
        version: Some("1.0.0"),
        config: Some(&config),
    };
    executor
        .execute_configured(target, &request, Some(&config))
        .await
        .unwrap();
    executor
        .execute_authored(target, &request, authored)
        .await
        .unwrap();
    executor
        .execute_for_workflow(
            target,
            &request,
            authored,
            &workflow.definition.authored().id,
        )
        .await
        .unwrap();
    let events = Arc::new(Events::default());
    executor
        .execute_with_events(target, &request, Some(events.clone()))
        .await
        .unwrap();
    assert_eq!(
        *events.0.lock().unwrap(),
        vec![PluginExecutionEvent {
            kind: "progress".into(),
            payload: json!({"amount":7})
        }]
    );
    std::fs::remove_dir_all(root).unwrap();
}
#[test]
fn no_builtin_does_not_bind_host() {
    let trusted = Base.resolve("get", None).unwrap();
    let mut workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &[],
            },
        )
        .unwrap();
    workflow.steps[0].plugin_target = None;
    let factory = BuiltinDispatchFactory::new(Arc::new(Base), Arc::new(RejectHost));
    assert!(factory.driver(&workflow, &NodePayloads::new()).is_ok());
}
