use noko_adapter::{
    command_result::{CommandLifecycle, CommandResultHost},
    workflow_plugin::BuiltinWorkflow,
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use serde_json::{Value, json};
use std::{collections::BTreeSet, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

struct Fallback;
impl BuiltinWorkflow for Fallback {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("fallback".into())) })
    }
}
#[tokio::test]
async fn authored_command_and_synthetic_validation() {
    let dir = std::env::temp_dir().join(format!("noko-command-result-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&dir).unwrap();
    let dir = dir.canonicalize().unwrap();
    let exe = std::path::PathBuf::from("/bin/echo")
        .canonicalize()
        .unwrap();
    let host = CommandResultHost {
        workflow_id: noko_workflow::model::WorkflowId::new("flow").unwrap(),
        executables: BTreeSet::from([exe.clone()]),
        working_roots: vec![dir.clone()],
        base_directory: dir.clone(),
        env_allowlist: BTreeSet::new(),
        allow_templated_arguments: true,
        timeout_ceiling: Duration::from_secs(5),
        runner: Arc::new(noko_procrun::SystemProcessRunner),
        pool: Arc::new(
            noko_sandbox::AdmissionPool::new(
                &dir.join("admission"),
                1,
                Duration::from_secs(5),
                Duration::ZERO,
            )
            .unwrap(),
        ),
        weight: 1,
        lifecycle: Arc::new(CommandLifecycle::default()),
        fallback: Arc::new(Fallback),
    };
    let request = PluginExecutionRequest {
        operation_id: "fixture".into(),
        input: json!({"message":"hello"}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let cfg =
        json!({"executable":exe,"arguments":["{{ input.message }}"],"context":{"fixture":true}});
    let outcome = host
        .execute_for_workflow(
            "noko/command-result",
            &request,
            PluginAuthoredContext {
                version: Some("1"),
                config: cfg.as_object(),
            },
            &noko_workflow::model::WorkflowId::new("flow").unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(
        outcome.output,
        json!({"status":"completed","stdout":"hello\n","exit_code":0,"context":{"fixture":true}})
    );
    let invalid = json!({"executable":"/not/allowed"});
    assert!(
        host.execute_for_workflow(
            "noko/command-result",
            &request,
            PluginAuthoredContext {
                version: None,
                config: invalid.as_object()
            },
            &noko_workflow::model::WorkflowId::new("flow").unwrap(),
        )
        .await
        .is_err()
    );
    let overflow = json!({"executable":exe,"arguments":["long"],"maximumStdoutBytes":2});
    let outcome = host
        .execute_for_workflow(
            "noko/command-result",
            &request,
            PluginAuthoredContext {
                version: None,
                config: overflow.as_object(),
            },
            &noko_workflow::model::WorkflowId::new("flow").unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(
        outcome.output,
        json!({"status":"invalid_summary","context":Value::Null})
    );
    std::fs::remove_dir_all(dir).unwrap();
}

struct TimeoutRunner;
impl noko_procrun::ProcessRunner for TimeoutRunner {
    fn run<'a>(
        &'a self,
        _spec: noko_procrun::CommandSpec,
        _cancel: CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async { Err(noko_procrun::ProcrunError::Timeout) })
    }
    fn run_with_shutdown<'a>(
        &'a self,
        _spec: noko_procrun::CommandSpec,
        _cancel: CancellationToken,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = noko_procrun::ProcessReport> + Send + 'a>>
    {
        Box::pin(async {
            noko_procrun::ProcessReport {
                result: Err(noko_procrun::ProcrunError::Timeout),
                shutdown: noko_procrun::ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}
#[tokio::test]
async fn synthetic_timeout_is_projected() {
    let dir = std::env::temp_dir().join(format!("noko-command-result-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&dir).unwrap();
    let dir = dir.canonicalize().unwrap();
    let exe = std::path::PathBuf::from("/bin/echo")
        .canonicalize()
        .unwrap();
    let host = CommandResultHost {
        workflow_id: noko_workflow::model::WorkflowId::new("flow").unwrap(),
        executables: BTreeSet::from([exe.clone()]),
        working_roots: vec![dir.clone()],
        base_directory: dir.clone(),
        env_allowlist: BTreeSet::new(),
        allow_templated_arguments: true,
        timeout_ceiling: Duration::from_secs(5),
        runner: Arc::new(TimeoutRunner),
        pool: Arc::new(
            noko_sandbox::AdmissionPool::new(
                &dir.join("admission"),
                1,
                Duration::from_secs(5),
                Duration::ZERO,
            )
            .unwrap(),
        ),
        weight: 1,
        lifecycle: Arc::new(CommandLifecycle::default()),
        fallback: Arc::new(Fallback),
    };
    let request = PluginExecutionRequest {
        operation_id: "synthetic".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let cfg = json!({"executable":exe});
    let result = host
        .execute_for_workflow(
            "noko/command-result",
            &request,
            PluginAuthoredContext {
                version: None,
                config: cfg.as_object(),
            },
            &noko_workflow::model::WorkflowId::new("flow").unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(result.output, json!({"status":"timed_out","context":null}));
    std::fs::remove_dir_all(dir).unwrap();
}

struct UncertainRunner;
impl noko_procrun::ProcessRunner for UncertainRunner {
    fn run<'a>(
        &'a self,
        _: noko_procrun::CommandSpec,
        _: CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async { Err(noko_procrun::ProcrunError::OwnershipLost) })
    }
}

#[tokio::test]
async fn uncertain_shutdown_retains_admission_and_fences_lifecycle() {
    let dir = std::env::temp_dir().join(format!("noko-command-uncertain-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&dir).unwrap();
    let dir = dir.canonicalize().unwrap();
    let exe = std::path::PathBuf::from("/bin/echo")
        .canonicalize()
        .unwrap();
    let pool = Arc::new(
        noko_sandbox::AdmissionPool::new(
            &dir.join("admission"),
            1,
            Duration::from_secs(5),
            Duration::ZERO,
        )
        .unwrap(),
    );
    let host = CommandResultHost {
        workflow_id: noko_workflow::model::WorkflowId::new("flow").unwrap(),
        executables: BTreeSet::from([exe.clone()]),
        working_roots: vec![dir.clone()],
        base_directory: dir,
        env_allowlist: BTreeSet::new(),
        allow_templated_arguments: false,
        timeout_ceiling: Duration::from_secs(5),
        runner: Arc::new(UncertainRunner),
        pool: pool.clone(),
        weight: 1,
        lifecycle: Arc::new(CommandLifecycle::default()),
        fallback: Arc::new(Fallback),
    };
    let request = PluginExecutionRequest {
        operation_id: "fixture".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let cfg = json!({"executable":exe});
    let workflow = noko_workflow::model::WorkflowId::new("flow").unwrap();
    let authored = || PluginAuthoredContext {
        version: None,
        config: cfg.as_object(),
    };
    assert_eq!(
        host.execute_authored("noko/command-result", &request, authored())
            .await
            .unwrap_err()
            .0,
        "validated workflow identity required"
    );
    let other = noko_workflow::model::WorkflowId::new("other").unwrap();
    assert_eq!(
        host.execute_for_workflow("noko/command-result", &request, authored(), &other)
            .await
            .unwrap_err()
            .0,
        "invalid or unauthorized workflow"
    );
    assert_eq!(
        host.execute_for_workflow("noko/command-result", &request, authored(), &workflow)
            .await
            .unwrap_err()
            .0,
        "command shutdown unverified"
    );
    assert_eq!(
        host.execute_for_workflow("noko/command-result", &request, authored(), &workflow)
            .await
            .unwrap_err()
            .0,
        "command lifecycle unavailable"
    );
    let result = pool
        .acquire(
            1,
            tokio::time::Instant::now() + Duration::from_millis(30),
            &CancellationToken::new(),
        )
        .await;
    assert!(result.is_err());
}

struct PendingRunner(Arc<tokio::sync::Notify>);
impl noko_procrun::ProcessRunner for PendingRunner {
    fn run<'a>(
        &'a self,
        _: noko_procrun::CommandSpec,
        _: CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            self.0.notify_one();
            std::future::pending().await
        })
    }
}

#[tokio::test]
async fn dropped_request_remains_fenced_while_other_lifecycle_runs() {
    let dir = std::env::temp_dir().join(format!("noko-command-drop-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&dir).unwrap();
    let dir = dir.canonicalize().unwrap();
    let exe = std::path::PathBuf::from("/bin/echo")
        .canonicalize()
        .unwrap();
    let pool = Arc::new(
        noko_sandbox::AdmissionPool::new(
            &dir.join("admission"),
            2,
            Duration::from_secs(5),
            Duration::ZERO,
        )
        .unwrap(),
    );
    let started = Arc::new(tokio::sync::Notify::new());
    let make_host = |runner: Arc<dyn noko_procrun::ProcessRunner>| CommandResultHost {
        workflow_id: noko_workflow::model::WorkflowId::new("flow").unwrap(),
        executables: BTreeSet::from([exe.clone()]),
        working_roots: vec![dir.clone()],
        base_directory: dir.clone(),
        env_allowlist: BTreeSet::new(),
        allow_templated_arguments: false,
        timeout_ceiling: Duration::from_secs(5),
        runner,
        pool: pool.clone(),
        weight: 1,
        lifecycle: Arc::new(CommandLifecycle::default()),
        fallback: Arc::new(Fallback),
    };
    let host = Arc::new(make_host(Arc::new(PendingRunner(started.clone()))));
    let other = make_host(Arc::new(TimeoutRunner));
    let cfg = json!({"executable":exe});
    let runner_host = host.clone();
    let runner_cfg = cfg.clone();
    let task = tokio::spawn(async move {
        let request = PluginExecutionRequest {
            operation_id: "pending".into(),
            input: json!({}),
            attachments: vec![],
            cancel: CancellationToken::new(),
        };
        let workflow = noko_workflow::model::WorkflowId::new("flow").unwrap();
        runner_host
            .execute_for_workflow(
                "noko/command-result",
                &request,
                PluginAuthoredContext {
                    version: None,
                    config: runner_cfg.as_object(),
                },
                &workflow,
            )
            .await
    });
    started.notified().await;
    let request = PluginExecutionRequest {
        operation_id: "other".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let workflow = noko_workflow::model::WorkflowId::new("flow").unwrap();
    let authored = || PluginAuthoredContext {
        version: None,
        config: cfg.as_object(),
    };
    assert_eq!(
        other
            .execute_for_workflow("noko/command-result", &request, authored(), &workflow)
            .await
            .unwrap()
            .output["status"],
        "timed_out"
    );
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    assert_eq!(
        host.execute_for_workflow("noko/command-result", &request, authored(), &workflow)
            .await
            .unwrap_err()
            .0,
        "command lifecycle unavailable"
    );
}
