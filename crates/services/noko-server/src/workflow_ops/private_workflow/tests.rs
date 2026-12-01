use super::host::*;
use crate::workflow_ops::{PrivateBackend, PrivatePolicy, WorkflowOpsGrant};
use noko_plugin::invocation::ScopeSet;
use noko_workflow::{instance::sandbox::Sandbox, model::WorkflowId};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{
        Arc, OnceLock,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

struct Backend;
impl PrivateBackend for Backend {}
struct Launcher {
    calls: AtomicUsize,
    output: Value,
    failure: Option<WorkerFailure>,
    expected_backend: Arc<dyn PrivateBackend>,
}
impl PrivateWorkerLauncher for Launcher {
    fn launch<'a>(
        &'a self,
        backend: &'a dyn PrivateBackend,
        sandbox: &'a Sandbox,
        request: WorkerRequest,
        deadline: Instant,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = Result<WorkerOutput, WorkerFailure>> + Send + 'a>,
    > {
        self.calls.fetch_add(1, Ordering::SeqCst);
        assert!(std::ptr::eq(backend, self.expected_backend.as_ref()));
        assert_eq!(*sandbox, super::tests::sandbox());
        assert_eq!(request.version, 2);
        assert_eq!(
            serde_json::to_value(&request.plan).unwrap(),
            json!({
                "workflowId": "child", "definitionRoot": "/app/workflows", "variables": {},
                "outputSchema": {"type":"object", "required":["ok"], "properties":{"ok":{"type":"boolean"}}},
                "maxSteps": 5, "maxConcurrency": null, "timeoutSeconds": null,
                "xUsageScope": null, "failureStages": null, "cacheSpaces": null,
                "temporaryStorageMiB": null, "entryStepId": null
            })
        );
        assert_eq!(deadline, test_deadline());
        assert_eq!(
            request.environment,
            BTreeMap::from([("SAFE".into(), "value".into())])
        );
        assert_eq!(
            request.credentials,
            BTreeMap::from([(".config/token".into(), "secret".into())])
        );
        Box::pin(async move {
            if let Some(failure) = self.failure {
                return Err(failure);
            }
            Ok(WorkerOutput {
                root_output: self.output.clone(),
                provider: "untrusted".into(),
                model: "untrusted".into(),
                prompt_text: String::new(),
                vendor_session_id: None,
                usage: None,
            })
        })
    }
}
fn config() -> Value {
    json!({"workflowId":"child", "maxSteps":5, "outputSchema":{"type":"object", "required":["ok"], "properties":{"ok":{"type":"boolean"}}}})
}
fn sandbox() -> Sandbox {
    serde_json::from_value(json!({"backend":"container", "ephemeralHome":true, "credentialEnvironment":{"TOKEN":".config/token"}})).unwrap()
}
fn grant(workflow: &WorkflowId) -> WorkflowOpsGrant {
    WorkflowOpsGrant {
        owner: "owner".into(),
        workflow_id: workflow.clone(),
        pinned: None,
        allowed: BTreeSet::from(["noko/private-workflow".into()]),
        create: None,
        private: Some(PrivatePolicy {
            backend: Arc::new(Backend),
            host: None,
        }),
        nested_depth_remaining: 0,
    }
}
fn test_deadline() -> Instant {
    static DEADLINE: OnceLock<Instant> = OnceLock::new();
    *DEADLINE.get_or_init(|| Instant::now() + Duration::from_secs(300))
}
fn call<'a>(
    grant: Option<&'a WorkflowOpsGrant>,
    scope: &'a ScopeSet,
    workflow: &'a WorkflowId,
    sandbox: &'a Sandbox,
    runtime: &'a BTreeMap<String, String>,
) -> Invocation<'a> {
    Invocation {
        grant,
        ceiling: scope,
        owner: "owner",
        workflow,
        version: Some("1"),
        sandbox,
        has_outer_container: false,
        config: config(),
        environment: BTreeMap::from([("SAFE".into(), "value".into())]),
        runtime_environment: runtime,
        deadline: Some(test_deadline()),
    }
}
fn launcher(output: Value, grant: &WorkflowOpsGrant) -> Launcher {
    Launcher {
        calls: AtomicUsize::new(0),
        output,
        failure: None,
        expected_backend: grant.private.as_ref().unwrap().backend.clone(),
    }
}
#[tokio::test]
async fn host_validates_and_forces_metadata() {
    let workflow = WorkflowId::new("parent").unwrap();
    let grant = grant(&workflow);
    let scope = ScopeSet::new(["noko/private-workflow"]).unwrap();
    let sandbox = sandbox();
    let runtime = BTreeMap::from([("TOKEN".into(), "secret".into())]);
    let fake = launcher(json!({"ok":true}), &grant);
    let output = execute(
        &fake,
        call(Some(&grant), &scope, &workflow, &sandbox, &runtime),
    )
    .await
    .unwrap();
    assert_eq!(output.root_output, json!({"ok":true}));
    assert_eq!(output.provider, "noko-private-workflow");
    assert_eq!(output.model, "child");
    assert_eq!(fake.calls.load(Ordering::SeqCst), 1);
    let invalid = launcher(json!({"ok":"no"}), &grant);
    assert!(matches!(
        execute(
            &invalid,
            call(Some(&grant), &scope, &workflow, &sandbox, &runtime)
        )
        .await,
        Err(HostFailure::InvalidOutput)
    ));
}
#[tokio::test]
async fn refusals_happen_before_launch_and_errors_are_redacted() {
    let workflow = WorkflowId::new("parent").unwrap();
    let grant = grant(&workflow);
    let scope = ScopeSet::new(["noko/private-workflow"]).unwrap();
    let sandbox = sandbox();
    let runtime = BTreeMap::from([("TOKEN".into(), "secret".into())]);
    let fake = launcher(json!({"ok":true}), &grant);
    assert!(matches!(
        execute(&fake, call(None, &scope, &workflow, &sandbox, &runtime)).await,
        Err(HostFailure::Unauthorized)
    ));
    let mut bad = call(Some(&grant), &scope, &workflow, &sandbox, &runtime);
    bad.config["maxConcurrency"] = json!(17);
    assert!(matches!(
        execute(&fake, bad).await,
        Err(HostFailure::InvalidConfiguration)
    ));
    let mut bad = call(Some(&grant), &scope, &workflow, &sandbox, &runtime);
    bad.environment.insert("PATH".into(), "x".into());
    assert!(matches!(
        execute(&fake, bad).await,
        Err(HostFailure::InvalidConfiguration)
    ));
    let mut bad = call(Some(&grant), &scope, &workflow, &sandbox, &runtime);
    bad.has_outer_container = true;
    assert!(matches!(
        execute(&fake, bad).await,
        Err(HostFailure::Policy)
    ));
    assert_eq!(fake.calls.load(Ordering::SeqCst), 0);
    for (error, expected) in [
        (WorkerFailure::Timeout, "private workflow deadline expired"),
        (
            WorkerFailure::Transport,
            "private workflow transport failed",
        ),
        (
            WorkerFailure::Execution,
            "private workflow execution failed",
        ),
        (
            WorkerFailure::InvalidOutput,
            "private workflow output contract rejected",
        ),
    ] {
        let fake = Launcher {
            calls: AtomicUsize::new(0),
            output: Value::Null,
            failure: Some(error),
            expected_backend: grant.private.as_ref().unwrap().backend.clone(),
        };
        let result = execute(
            &fake,
            call(Some(&grant), &scope, &workflow, &sandbox, &runtime),
        )
        .await;
        assert_eq!(result.err().unwrap().message(), expected);
    }
}

#[tokio::test]
async fn invalid_inputs_and_expired_deadline_never_launch() {
    let workflow = WorkflowId::new("parent").unwrap();
    let grant = grant(&workflow);
    let scope = ScopeSet::new(["noko/private-workflow"]).unwrap();
    let sandbox = sandbox();
    let runtime = BTreeMap::from([("TOKEN".into(), "secret".into())]);
    let fake = launcher(json!({"ok": true}), &grant);
    for (field, value) in [
        ("workflowId", json!("../escape")),
        ("definitionRoot", json!("/a/../b")),
        ("maxSteps", json!(10001)),
        ("timeoutSeconds", json!(0)),
        ("temporaryStorageMiB", json!(63)),
        ("entryStepId", json!("bad/id")),
        ("failureStages", json!({"valid": "Bad"})),
        ("outputSchema", json!({"type":"bogus"})),
        ("unknown", json!(true)),
        ("cacheSpaces", json!(["x-gateway-users"])),
    ] {
        let mut input = call(Some(&grant), &scope, &workflow, &sandbox, &runtime);
        input.config[field] = value;
        assert!(
            matches!(
                execute(&fake, input).await,
                Err(HostFailure::InvalidConfiguration)
            ),
            "{field}"
        );
    }
    let mut input = call(Some(&grant), &scope, &workflow, &sandbox, &runtime);
    input.deadline = Some(Instant::now() - Duration::from_secs(1));
    assert!(matches!(
        execute(&fake, input).await,
        Err(HostFailure::Timeout)
    ));
    let scope_empty = ScopeSet::default();
    assert!(matches!(
        execute(
            &fake,
            call(Some(&grant), &scope_empty, &workflow, &sandbox, &runtime)
        )
        .await,
        Err(HostFailure::Unauthorized)
    ));
    let no_credentials = BTreeMap::new();
    assert!(matches!(
        execute(
            &fake,
            call(Some(&grant), &scope, &workflow, &sandbox, &no_credentials)
        )
        .await,
        Err(HostFailure::InvalidConfiguration)
    ));
    assert_eq!(fake.calls.load(Ordering::SeqCst), 0);
}
