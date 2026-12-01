use std::sync::Mutex;

use super::*;
use crate::workflow_ops::{CreatePolicy, nested::NestedWorkflowLauncher};
use noko_clock::FakeClock;
use noko_registry::catalog::Catalog;
use noko_runner::runner::{
    WorkflowRunner,
    execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
};
use noko_session::{
    ExecutionId, ExecutionStatus, SessionId, SessionSnapshot, SessionStatus, StepExecution,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId},
    validate::{PluginCatalog, ValidatedStep},
};
use serde_json::json;
use std::{
    collections::BTreeSet, fs, future::Future, os::unix::fs::PermissionsExt, pin::Pin, sync::Arc,
};
use tokio_util::sync::CancellationToken;

struct Generate {
    mode: &'static str,
}
impl Generator for Generate {
    fn generate<'a>(
        &'a self,
        id: &'a str,
        _: &'a str,
        _: &'a str,
        _: &'a str,
        _: &'a PluginExecutionIdentity,
        _: CancellationToken,
    ) -> noko_session::AdapterFuture<'a, Vec<u8>> {
        Box::pin(async move {
            let node = match self.mode {
                "escalation" => {
                    json!({"id":"n","kind":"plugin","pluginId":"noko/workflow-create-register-run"})
                }
                "invalid" => json!({"id":"n","kind":"agent"}),
                _ => json!({"id":"n","kind":"agent"}),
            };
            let step = if self.mode == "invalid" {
                "missing"
            } else {
                "n"
            };
            let mut definition = json!({"id":id,"nodes":[node],"steps":[{"id":"n","nodeId":step}]});
            if self.mode == "timeout" {
                definition["steps"][0]["timeoutMs"] = json!(1);
            }
            Ok(serde_json::to_vec(&definition).unwrap())
        })
    }
}
struct SyntheticFactory {
    clock: Arc<dyn noko_clock::Clock>,
    hang: Option<Arc<Mutex<Option<CancellationToken>>>>,
}
struct SyntheticAdapter(Option<Arc<Mutex<Option<CancellationToken>>>>);
impl noko_runner::dispatch::MonitoredNodeAdapter for SyntheticAdapter {
    fn execute_monitored<'a>(
        &'a self,
        _: &'a noko_session::NodePayload,
        ctx: &'a noko_runner::dispatch::AttemptExecutionContext,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async move {
            if let Some(hang) = &self.0 {
                *hang.lock().unwrap() = Some(ctx.cancel.clone());
                ctx.cancel.cancelled().await;
                return Err(AdapterError("cancelled".into()));
            }
            Ok(noko_session::NodeOutcome {
                output: json!({"synthetic":true}),
            })
        })
    }
    fn teardown_policy(&self) -> noko_runner::dispatch::LegacyTeardownPolicy {
        noko_runner::dispatch::LegacyTeardownPolicy::MonitoredVerifiedBy(Arc::new(SyntheticProof))
    }
}
struct SyntheticProof;
impl noko_runner::dispatch::LegacyTeardownHook for SyntheticProof {
    fn stop_and_wait<'a>(
        &'a self,
        _: &'a noko_runner::dispatch::AttemptExecutionContext,
    ) -> noko_session::AdapterFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
}
struct SyntheticOutput;
impl noko_runner::runner::dispatch::MonitoredOutput for SyntheticOutput {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: Value::Null,
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
}
struct SyntheticReceipt;
impl noko_runner::dispatch::BackendEventReceipt for SyntheticReceipt {
    fn persist<'a>(
        &'a self,
        _: &'a noko_runner::dispatch::ObservedBackendEvent,
    ) -> noko_session::AdapterFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
}
impl crate::workflow_ops::nested::ChildDriverFactory for SyntheticFactory {
    fn build(
        &self,
        workflow: &noko_workflow::validate::ValidatedWorkflow,
        _: &noko_workflow::validate::NodePayloads,
        deadline: chrono::DateTime<chrono::Utc>,
        teardown_timeout: std::time::Duration,
    ) -> Result<noko_runner::runner::dispatch::MonitoredDriver, AdapterError> {
        use noko_runner::runner::dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind};
        let nodes = workflow
            .steps
            .iter()
            .map(|step| {
                (
                    step.step.node_id.clone(),
                    MonitoredConfig {
                        kind: MonitoredKind::Agent {
                            adapter: Arc::new(SyntheticAdapter(self.hang.clone())),
                            force_read_only: true,
                        },
                        payload: noko_session::NodePayload {
                            input: Value::Null,
                            tool_policy: noko_session::ToolPolicy {
                                preset: noko_session::ToolPolicyPreset::ReadOnly,
                            },
                        },
                        stall: noko_workflow::model::policy::resolve_stall_recovery(
                            None, None, None, None,
                        ),
                        deadline: Some(deadline),
                        teardown_timeout,
                    },
                )
            })
            .collect();
        Ok(MonitoredDriver {
            nodes,
            clock: self.clock.clone(),
            receipt: Arc::new(SyntheticReceipt),
            observer: None,
            follow_up: None,
            workspace_probe: None,
            output: Arc::new(SyntheticOutput),
        })
    }
}
#[tokio::test]
async fn creates_reuses_and_rejects_invalid_requests() {
    let temp = tempfile::tempdir().unwrap();
    fs::set_permissions(temp.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("temporary-workflows");
    let state = root.join(".registry-state");
    fs::create_dir_all(state.join("locks")).unwrap();
    fs::create_dir_all(state.join("transactions")).unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    fs::set_permissions(
        state.join("transactions"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(base.join("home")).unwrap();
    fs::create_dir(base.join("project")).unwrap();
    let registry =
        || MutableRegistry::with_history_home(root.clone(), base.clone(), base.join("home"));
    let service = RegistryService::with_catalog(
        registry(),
        Catalog::new(base.join("project"), base.clone(), registry()),
    );
    let store = SqliteStore::from_database(schema::open(&base).unwrap());
    let now = chrono::Utc::now();
    let parent_id = SessionId::new("parent").unwrap();
    let workflow = WorkflowId::new("parent-workflow").unwrap();
    let execution = ExecutionId::new("parent-execution").unwrap();
    let parent = SessionSnapshot {
        session_id: parent_id.clone(),
        root_session_id: parent_id.clone(),
        parent_session_id: None,
        workflow_id: workflow.clone(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: Some(StepId::new("s").unwrap()),
        created_at: now,
        updated_at: now,
        executions: vec![StepExecution {
            execution_id: execution.clone(),
            step_id: StepId::new("s").unwrap(),
            node_id: NodeId::new("n").unwrap(),
            attempt: 1,
            status: ExecutionStatus::Running,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: json!({}),
            accepted_output: None,
            output_digest: None,
            started_at: now,
            completed_at: None,
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: json!({}),
        }],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    store
        .create_owned_snapshot_with_admission(&parent, "owner", workflow.as_str(), &json!({}))
        .unwrap();
    let identity = PluginExecutionIdentity {
        workflow_execution_id: parent_id,
        step_execution_id: execution,
        attempt: std::num::NonZeroU32::new(1).unwrap(),
        predecessors: vec![],
    };
    let grant = WorkflowOpsGrant {
        owner: "owner".into(),
        workflow_id: workflow.clone(),
        pinned: None,
        allowed: BTreeSet::from([ID.into()]),
        create: Some(CreatePolicy {
            backend_models: BTreeSet::from([("synthetic".into(), "test".into())]),
            id_prefix: "gen".into(),
            max_prompt_bytes: 100,
            host: None,
        }),
        private: None,
        nested_depth_remaining: 1,
    };
    let ceiling = ScopeSet::new([ID]).unwrap();
    let catalog = PluginCatalog::default();
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let runner = WorkflowRunner::default();
    let lock = tokio::sync::Mutex::new(());
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(FakeClock::new(now));
    let driver = SyntheticFactory {
        clock: clock.clone(),
        hang: None,
    };
    let launcher = NestedWorkflowLauncher {
        store: &store,
        runner: &runner,
        driver_factory: &driver,
        backend: "synthetic",
        model: "test",
        timeout: std::time::Duration::from_secs(5),
        clock: clock.clone(),
        lock: &lock,
        cancel: CancellationToken::new(),
        max_steps: 2,
    };
    let invoke = |owner: &'static str, prompt: &'static str| CreateInvocation {
        grant: &grant,
        ceiling: &ceiling,
        owner,
        workflow: &workflow,
        identity: &identity,
        prompt,
        backend: "synthetic",
        model: "test",
        validation: &validation,
        cancel: CancellationToken::new(),
    };
    assert!(
        launcher
            .authenticate(
                "owner",
                &WorkflowId::new("wrong-parent").unwrap(),
                &identity
            )
            .is_err()
    );
    let forged_identity = PluginExecutionIdentity {
        step_execution_id: ExecutionId::new("forged").unwrap(),
        ..identity.clone()
    };
    assert!(
        launcher
            .authenticate("owner", &workflow, &forged_identity)
            .is_err()
    );
    let mut wrong_backend = invoke("owner", "hello");
    wrong_backend.backend = "wrong";
    assert_eq!(
        execute(
            &service,
            &registry(),
            &Generate { mode: "ok" },
            &launcher,
            wrong_backend
        )
        .await
        .unwrap_err()
        .0,
        "workflow operation unauthorized"
    );
    let mut zero_depth_grant = grant.clone();
    zero_depth_grant.nested_depth_remaining = 0;
    let mut zero_depth = invoke("owner", "hello");
    zero_depth.grant = &zero_depth_grant;
    assert_eq!(
        execute(
            &service,
            &registry(),
            &Generate { mode: "ok" },
            &launcher,
            zero_depth
        )
        .await
        .unwrap_err()
        .0,
        "workflow operation unauthorized"
    );
    assert!(
        execute(
            &service,
            &registry(),
            &Generate { mode: "ok" },
            &launcher,
            invoke("wrong", "hello")
        )
        .await
        .is_err()
    );
    assert!(
        execute(
            &service,
            &registry(),
            &Generate { mode: "timeout" },
            &launcher,
            invoke("owner", "authored-timeout")
        )
        .await
        .is_err()
    );
    assert!(
        execute(
            &service,
            &registry(),
            &Generate { mode: "invalid" },
            &launcher,
            invoke("owner", "invalid")
        )
        .await
        .is_err()
    );
    assert!(
        execute(
            &service,
            &registry(),
            &Generate { mode: "escalation" },
            &launcher,
            invoke("owner", "escalation")
        )
        .await
        .is_err()
    );
    let first = execute(
        &service,
        &registry(),
        &Generate { mode: "ok" },
        &launcher,
        invoke("owner", "hello"),
    )
    .await
    .unwrap();
    let second = execute(
        &service,
        &registry(),
        &Generate { mode: "ok" },
        &launcher,
        invoke("owner", "hello"),
    )
    .await
    .unwrap();
    assert_eq!(first, second);
    // The same invocation may not replay a receipt for a different generated definition.
    assert!(
        execute(
            &service,
            &registry(),
            &Generate { mode: "ok" },
            &launcher,
            invoke("owner", "different")
        )
        .await
        .is_err()
    );
    let id = first["generatedReceipt"]["sessionId"].as_str().unwrap();
    let admitted = store
        .load_owned_snapshot_with_admission(&SessionId::new(id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    assert!(admitted.admission.is_some());
    assert_eq!(admitted.snapshot.status, SessionStatus::Completed);
    let workflow_path = root
        .join(first["generatedWorkflowId"].as_str().unwrap())
        .join("workflow.json");
    let mut existing: Value = serde_json::from_slice(&fs::read(&workflow_path).unwrap()).unwrap();
    existing["description"] = json!("conflict");
    fs::write(&workflow_path, serde_json::to_vec(&existing).unwrap()).unwrap();
    assert_eq!(
        execute(
            &service,
            &registry(),
            &Generate { mode: "ok" },
            &launcher,
            invoke("owner", "hello")
        )
        .await
        .unwrap_err()
        .0,
        "workflow registration conflict"
    );
    let mut timeout_parent = parent.clone();
    timeout_parent.session_id = SessionId::new("timeout-parent").unwrap();
    timeout_parent.root_session_id = timeout_parent.session_id.clone();
    timeout_parent.executions[0].execution_id = ExecutionId::new("timeout-execution").unwrap();
    store
        .create_owned_snapshot_with_admission(
            &timeout_parent,
            "owner",
            workflow.as_str(),
            &json!({}),
        )
        .unwrap();
    let timeout_identity = PluginExecutionIdentity {
        workflow_execution_id: timeout_parent.session_id.clone(),
        step_execution_id: timeout_parent.executions[0].execution_id.clone(),
        attempt: std::num::NonZeroU32::new(1).unwrap(),
        predecessors: vec![],
    };
    let observed_cancel = Arc::new(Mutex::new(None));
    let hanging = SyntheticFactory {
        clock: clock.clone(),
        hang: Some(observed_cancel.clone()),
    };
    let timed_launcher = NestedWorkflowLauncher {
        driver_factory: &hanging,
        ..launcher
    };
    let timed_call = || CreateInvocation {
        grant: &grant,
        ceiling: &ceiling,
        owner: "owner",
        workflow: &workflow,
        identity: &timeout_identity,
        prompt: "timeout",
        backend: "synthetic",
        model: "test",
        validation: &validation,
        cancel: CancellationToken::new(),
    };
    let timed_registry = registry();
    let generator = Generate { mode: "ok" };
    let mut execution = Box::pin(execute(
        &service,
        &timed_registry,
        &generator,
        &timed_launcher,
        timed_call(),
    ));
    tokio::select! { result = &mut execution => panic!("unexpected completion: {result:?}"), () = async { while observed_cancel.lock().unwrap().is_none() { tokio::task::yield_now().await; } } => {} }
    drop(execution);
    assert!(
        observed_cancel
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .is_cancelled()
    );
    let key = noko_session::InvocationKey::derive(
        &timeout_identity.workflow_execution_id,
        &timeout_identity.step_execution_id,
        "workflow-create-register-run:1",
    );
    let invocation = noko_session::NestedInvocationStore::load(&store, &key)
        .unwrap()
        .unwrap();
    assert!(invocation.is_fenced());
    assert!(
        execute(
            &service,
            &registry(),
            &Generate { mode: "ok" },
            &timed_launcher,
            timed_call()
        )
        .await
        .is_err()
    );
}

#[path = "create_runner_test.rs"]
mod runner_test;

#[path = "create_lifecycle_tests.rs"]
mod lifecycle_test;
