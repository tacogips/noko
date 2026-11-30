#![cfg(unix)]
use noko_adapter::workflow_plugin::{
    BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter, routine::RoutineBuiltinWorkflow,
};
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    PluginExecutor,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{model::WorkflowId, plugin::AuthorizedPluginTarget};
use serde_json::{Value, json};
use std::{collections::BTreeMap, os::unix::fs::PermissionsExt, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

struct Activator(std::sync::atomic::AtomicUsize);
impl noko_registry::routine::Activator for Activator {
    fn deactivate(&self, workflow: &str) -> Result<(), String> {
        assert_eq!(workflow, "flow");
        self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Ok(())
    }
}
struct Ports;
impl BuiltinWorkflow for Ports {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected".into())) })
    }
}
impl WorkflowCommand for Ports {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        unreachable!()
    }
    fn output(&self, _: &AuthorizedPluginTarget, _: &[u8]) -> Result<Value, AdapterError> {
        unreachable!()
    }
}
async fn call<'a>(
    adapter: &'a WorkflowPluginAdapter<'a>,
    workflow: &'a WorkflowId,
    target: &'a AuthorizedPluginTarget,
    input: Value,
) -> Result<NodeOutcome, AdapterError> {
    let request = PluginExecutionRequest {
        operation_id: "step".into(),
        input,
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    adapter
        .execute_for_workflow(target, &request, PluginAuthoredContext::default(), workflow)
        .await
}
fn target(op: &str) -> AuthorizedPluginTarget {
    AuthorizedPluginTarget::BuiltIn {
        canonical_id: noko_workflow::model::PluginId::new(format!("noko/routine-{op}")).unwrap(),
    }
}
#[tokio::test]
async fn authorized_routine_operations_survive_reopen_and_preserve_origin() {
    let root = std::env::temp_dir().join(format!(
        "noko-routine-{}-{}",
        std::process::id(),
        uuid::Uuid::new_v4()
    ));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let dbroot = root.join("db");
    let events = root.join("events");
    std::fs::create_dir(&dbroot).unwrap();
    std::fs::set_permissions(&dbroot, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow = WorkflowId::new("flow").unwrap();
    let wrong = WorkflowId::new("wrong").unwrap();
    let ports = Ports;
    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap();
    let registry = PluginInvocationRegistry::new();
    let host = PluginLaunchHost {
        app_root: root.clone(),
        owner_home: root.clone(),
        worker_executable: root.join("unused"),
        api_url: None,
        build_runtime_parent: None,
        build_tools: BTreeMap::new(),
    };
    let make_store = || {
        Arc::new(SqliteStore::from_database(
            schema::open(&dbroot.canonicalize().unwrap()).unwrap(),
        ))
    };
    let activator = Arc::new(Activator(std::sync::atomic::AtomicUsize::new(0)));
    let execute = |store| RoutineBuiltinWorkflow {
        store,
        workflow_id: workflow.clone(),
        event_root: events.clone(),
        store_root: dbroot.to_string_lossy().into_owned(),
        activator: Some(activator.clone()),
        bot_exists: None,
        fallback: &ports,
    };
    let id;
    {
        let builtins = execute(make_store());
        let adapter = WorkflowPluginAdapter {
            stores: &[],
            admission: &admission,
            registry: &registry,
            host: &host,
            bindings: &[],
            commands: &ports,
            builtins: &builtins,
            caller_ceiling: ScopeSet::default(),
            timeout: Duration::from_secs(1),
        };
        let noop = call(
            &adapter,
            &workflow,
            &target("complete"),
            json!({"conditionMet":false}),
        )
        .await
        .unwrap()
        .output;
        assert_eq!(noop["completed"], false);
        assert!(!events.exists());
        assert!(
            call(&adapter, &wrong, &target("create"), json!({}))
                .await
                .is_err()
        );
        assert!(
            call(
                &adapter,
                &wrong,
                &target("complete"),
                json!({"conditionMet":false})
            )
            .await
            .is_err()
        );
        assert!(
            call(&adapter, &workflow, &target("list"), json!({"limit":0}))
                .await
                .is_err()
        );
        assert!(call(&adapter,&workflow,&target("create"),json!({"name":"n","task":"t","workflow":"flow","every":"5m","eventRoot":"elsewhere"})).await.is_err());
        let create_config = json!({"origin":"{{ supplied_origin }}"});
        let create_request = PluginExecutionRequest {
            operation_id: "step".into(),
            input: json!({"routineName":"n","task":"t","workflow":"flow","every":"5m","deactivateWorkflowOnCompletion":true,"supplied_origin":{"kind":"synthetic"}}),
            attachments: vec![],
            cancel: CancellationToken::new(),
        };
        let create_target = target("create");
        let created = adapter
            .execute_for_workflow(
                &create_target,
                &create_request,
                PluginAuthoredContext {
                    version: None,
                    config: create_config.as_object(),
                },
                &workflow,
            )
            .await
            .unwrap()
            .output;
        id = created["routineId"].as_str().unwrap().to_owned();
        assert_eq!(created["routine"]["origin"]["kind"], "synthetic");
        let source = events.join("sources").join(format!("{id}-cron.json"));
        assert!(source.exists());
        std::fs::write(events.join("sources/unrelated.json"), b"keep").unwrap();
        let config = json!({"routineId":"{{ input_id }}", "conditionMet":"{{ flag }}"});
        let request = PluginExecutionRequest {
            operation_id: "step".into(),
            input: json!({"input_id":id,"flag":false}),
            attachments: vec![],
            cancel: CancellationToken::new(),
        };
        let configured_target = target("complete");
        let noop = adapter
            .execute_for_workflow(
                &configured_target,
                &request,
                PluginAuthoredContext {
                    version: None,
                    config: config.as_object(),
                },
                &workflow,
            )
            .await
            .unwrap()
            .output;
        assert_eq!(noop["completed"], false);
        assert_eq!(noop["routineId"], id);
        let limit_config = json!({"limit":"{{ input.maximum }}"});
        let limit_request = PluginExecutionRequest {
            operation_id: "step".into(),
            input: json!({"maximum":0}),
            attachments: vec![],
            cancel: CancellationToken::new(),
        };
        let list_target = target("list");
        assert!(
            adapter
                .execute_for_workflow(
                    &list_target,
                    &limit_request,
                    PluginAuthoredContext {
                        version: None,
                        config: limit_config.as_object()
                    },
                    &workflow
                )
                .await
                .is_err()
        );
    }
    {
        let other = root.join("other-db");
        std::fs::create_dir(&other).unwrap();
        std::fs::set_permissions(&other, std::fs::Permissions::from_mode(0o700)).unwrap();
        let other_store = Arc::new(SqliteStore::from_database(
            schema::open(&other.canonicalize().unwrap()).unwrap(),
        ));
        let builtins = RoutineBuiltinWorkflow {
            store: other_store,
            workflow_id: workflow.clone(),
            event_root: root.join("other-events"),
            store_root: other.to_string_lossy().into_owned(),
            activator: None,
            bot_exists: None,
            fallback: &ports,
        };
        let adapter = WorkflowPluginAdapter {
            stores: &[],
            admission: &admission,
            registry: &registry,
            host: &host,
            bindings: &[],
            commands: &ports,
            builtins: &builtins,
            caller_ceiling: ScopeSet::default(),
            timeout: Duration::from_secs(1),
        };
        assert!(
            call(&adapter, &workflow, &target("get"), json!({"routineId":id}))
                .await
                .is_err()
        );
    }
    {
        let builtins = execute(make_store());
        let adapter = WorkflowPluginAdapter {
            stores: &[],
            admission: &admission,
            registry: &registry,
            host: &host,
            bindings: &[],
            commands: &ports,
            builtins: &builtins,
            caller_ceiling: ScopeSet::default(),
            timeout: Duration::from_secs(1),
        };
        let got = call(&adapter, &workflow, &target("get"), json!({"routineId":id}))
            .await
            .unwrap()
            .output;
        assert_eq!(got["routine"]["status"], "active");
        let disabled = call(
            &adapter,
            &workflow,
            &target("update-status"),
            json!({"routineId":id,"status":"disabled"}),
        )
        .await
        .unwrap()
        .output;
        assert_eq!(disabled["routine"]["origin"]["kind"], "synthetic");
        let list = call(
            &adapter,
            &workflow,
            &target("list"),
            json!({"status":"disabled"}),
        )
        .await
        .unwrap()
        .output;
        assert_eq!(list["count"], 1);
        let completed = call(
            &adapter,
            &workflow,
            &target("complete"),
            json!({"routineId":id,"note":"done"}),
        )
        .await
        .unwrap()
        .output;
        assert_eq!(completed["routine"]["status"], "completed");
        assert_eq!(completed["routine"]["origin"]["kind"], "synthetic");
        assert_eq!(activator.0.load(std::sync::atomic::Ordering::SeqCst), 1);
        assert!(
            call(
                &adapter,
                &workflow,
                &target("delete"),
                json!({"routineId":id})
            )
            .await
            .is_ok()
        );
        assert!(
            call(&adapter, &workflow, &target("get"), json!({"routineId":id}))
                .await
                .is_err()
        );
        assert_eq!(
            std::fs::read(events.join("sources/unrelated.json")).unwrap(),
            b"keep"
        );
    }
    std::fs::remove_dir_all(&root).unwrap();
}
