use std::process::{Command, Output};

fn run(args: &[&str]) -> Output {
    let root = tempfile::tempdir().unwrap();
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", root.path().canonicalize().unwrap())
        .env("NOKO_STATE_DIR", root.path().join("state"))
        .current_dir(root.path().canonicalize().unwrap())
        .args(args)
        .output()
        .unwrap()
}
#[test]
fn run_endpoint_requires_auth_token() {
    let output = run(&["run", "workflow", "--endpoint", "http://127.0.0.1:1"]);
    assert_eq!(
        output.status.code(),
        Some(2),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}
#[test]
fn run_endpoint_rejects_plaintext_non_loopback() {
    let output = run(&[
        "run",
        "workflow",
        "--endpoint",
        "http://example.com",
        "--auth-token",
        "synthetic",
    ]);
    assert_eq!(
        output.status.code(),
        Some(2),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn run_endpoint_rejects_local_only_options() {
    let server = MockServer::start().await;
    for (flag, value) in [
        ("--mock-scenario", "scenario.json"),
        ("--attach", "node=file"),
        ("--session-store", "sessions"),
        ("--artifact-root", "artifacts"),
        ("--working-dir", "."),
        ("--workflow-definition-dir", "."),
        ("--scope", "user"),
        ("--resume-session-id", "id"),
        ("--agent-silence-warning-ms", "300"),
        ("--agent-silence-monitor-interval-ms", "100"),
        ("--instance", "name"),
        ("--instance-scope", "user"),
        ("--save-instance", "name"),
    ] {
        let output = run(&[
            "run",
            "workflow",
            "--endpoint",
            &server.uri(),
            "--auth-token",
            "synthetic",
            flag,
            value,
        ]);
        assert_eq!(
            output.status.code(),
            Some(2),
            "{flag}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        if matches!(flag, "--instance" | "--instance-scope" | "--save-instance") {
            assert!(
                String::from_utf8_lossy(&output.stderr).contains(&format!("{flag} is local-only"))
            );
        }
    }
    for flag in [
        "--retry-failed-step",
        "--from-registry",
        "--allow-git-commit",
        "--allow-git-push",
    ] {
        let output = run(&[
            "run",
            "workflow",
            "--endpoint",
            &server.uri(),
            "--auth-token",
            "synthetic",
            flag,
        ]);
        assert_eq!(
            output.status.code(),
            Some(2),
            "{flag}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(flag),
            "{flag}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[test]
fn topic_requires_a_fresh_remote_launch() {
    for args in [
        vec!["run", "workflow", "--topic", "topic:demo"],
        vec![
            "run",
            "workflow",
            "--endpoint",
            "http://127.0.0.1:1",
            "--auth-token",
            "synthetic",
            "--topic",
            "topic:demo",
            "--resume-session-id",
            "id",
        ],
    ] {
        let output = run(&args);
        assert_eq!(output.status.code(), Some(2));
        assert!(
            String::from_utf8_lossy(&output.stderr)
                .contains("--topic requires a fresh serve launch via --endpoint")
        );
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn run_endpoint_reports_autonomy_rejections() {
    for code in ["AUTONOMY_NOT_AVAILABLE", "TOPIC_POOL_NOT_ENABLED"] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"errors": [{"message": "rejected", "extensions": {"code": code}}]})))
            .mount(&server).await;
        let output = run(&[
            "run",
            "workflow",
            "--endpoint",
            &server.uri(),
            "--auth-token",
            "synthetic",
        ]);
        assert_eq!(output.status.code(), Some(1));
        assert!(String::from_utf8_lossy(&output.stderr).contains(code));
    }
}

use async_graphql::{
    EmptySubscription, Object, Request, ScalarType, Schema, Variables, async_trait::async_trait,
};
use noko_graphql::{
    Scope,
    execution::{
        ContinueSessionInput, ControlPlaneResult, ExecuteWorkflowInput,
        ExecuteWorkflowOptionsInput, ExecuteWorkflowPayload, ExecutionMutation, ExecutionPrincipal,
        ExecutionProvider, ExecutionRejection, RerunSessionInput, ResumeSessionInput,
        SessionMutationPayload, StopSessionInput, WorkflowExecutionSummary,
    },
};
use std::sync::{Arc, Mutex};
use wiremock::{
    Mock, MockServer, Request as WireRequest, Respond, ResponseTemplate, matchers::method,
};

#[derive(Default)]
struct Provider {
    seen: Mutex<Option<serde_json::Value>>,
    reject: bool,
}
#[async_trait]
impl ExecutionProvider for Provider {
    async fn workflow_execution(
        &self,
        _: &ExecutionPrincipal,
        _: &str,
    ) -> Result<Option<WorkflowExecutionSummary>, ExecutionRejection> {
        unreachable!()
    }
    async fn execute_workflow(
        &self,
        _: &ExecutionPrincipal,
        _: ExecuteWorkflowInput,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        unreachable!()
    }
    async fn execute_workflow_with_options(
        &self,
        _: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
        options: ExecuteWorkflowOptionsInput,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        if self.reject {
            return Err(ExecutionRejection {
                code: "UNSUPPORTED_OVERRIDE".into(),
                message: "unsupported".into(),
            });
        }
        *self.seen.lock().unwrap() = Some(
            serde_json::json!({"workflowName": input.workflow_name, "topic": input.topic, "runtimeVariables": input.runtime_variables.map(|v| v.to_value().into_json().unwrap()), "nodePatch": input.node_patch.map(|v| v.to_value().into_json().unwrap()), "maxSteps": input.max_steps, "maxConcurrency": input.max_concurrency, "stallRecovery": input.stall_recovery.map(|v| v.enabled), "entryStep": options.entry_step}),
        );
        Ok(ExecuteWorkflowPayload {
            workflow_execution_id: "execution".into(),
            session_id: "session".into(),
            status: "completed".into(),
            exit_code: 0,
        })
    }
    async fn rerun_session(
        &self,
        _: &ExecutionPrincipal,
        _: RerunSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        unreachable!()
    }
    async fn resume_session(
        &self,
        _: &ExecutionPrincipal,
        _: ResumeSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        unreachable!()
    }
    async fn stop_session(
        &self,
        _: &ExecutionPrincipal,
        _: StopSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        unreachable!()
    }
    async fn continue_session(
        &self,
        _: &ExecutionPrincipal,
        _: ContinueSessionInput,
    ) -> Result<ControlPlaneResult, ExecutionRejection> {
        unreachable!()
    }
}
struct Query;
#[Object]
impl Query {
    async fn health(&self) -> bool {
        true
    }
}
type TestSchema = Schema<Query, ExecutionMutation, EmptySubscription>;
struct Responder {
    schema: TestSchema,
    auth: Arc<Mutex<Vec<String>>>,
}
impl Respond for Responder {
    fn respond(&self, request: &WireRequest) -> ResponseTemplate {
        self.auth.lock().unwrap().push(
            request
                .headers
                .get("authorization")
                .map(|v| v.to_str().unwrap().to_owned())
                .unwrap_or_default(),
        );
        let body: serde_json::Value = serde_json::from_slice(&request.body).unwrap();
        let schema = self.schema.clone();
        let response = std::thread::spawn(move || {
            tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap()
                .block_on(
                    schema.execute(
                        Request::new(body["query"].as_str().unwrap())
                            .variables(Variables::from_json(body["variables"].clone()))
                            .data(ExecutionPrincipal::for_test("owner", Scope::Operate, true)),
                    ),
                )
        })
        .join()
        .unwrap();
        ResponseTemplate::new(200).set_body_json(serde_json::to_value(response).unwrap())
    }
}
async fn server(reject: bool) -> (MockServer, Arc<Provider>, Arc<Mutex<Vec<String>>>) {
    let provider = Arc::new(Provider {
        reject,
        ..Provider::default()
    });
    let schema = Schema::build(
        Query,
        ExecutionMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let auth = Arc::new(Mutex::new(Vec::new()));
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(Responder {
            schema,
            auth: auth.clone(),
        })
        .mount(&server)
        .await;
    (server, provider, auth)
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn run_endpoint_posts_execute_workflow_with_overrides() {
    let (server, provider, auth) = server(false).await;
    let output = run(&[
        "run",
        "workflow",
        "--endpoint",
        &server.uri(),
        "--auth-token",
        "synthetic",
        "--topic",
        "topic:demo",
        "--variables",
        r#"{"key":"value"}"#,
        "--node-patch",
        r#"{"one":{"model":"patched"}}"#,
        "--max-steps",
        "12",
        "--max-concurrency",
        "2",
        "--stall-recovery",
        "--entry-step",
        "one",
        "--output",
        "json",
    ]);
    assert_eq!(
        output.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["sessionId"], "session");
    assert_eq!(*auth.lock().unwrap(), ["Bearer synthetic"]);
    let seen = provider.seen.lock().unwrap().clone().unwrap();
    assert_eq!(
        seen,
        serde_json::json!({"workflowName":"workflow", "topic":"topic:demo", "runtimeVariables":{"key":"value"}, "nodePatch":{"one":{"model":"patched"}}, "maxSteps":12, "maxConcurrency":2, "stallRecovery":true, "entryStep":"one"})
    );
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn run_endpoint_maps_unsupported_override_to_exit_2() {
    let (server, _, _) = server(true).await;
    let output = run(&[
        "run",
        "workflow",
        "--endpoint",
        &server.uri(),
        "--auth-token",
        "synthetic",
    ]);
    assert_eq!(
        output.status.code(),
        Some(2),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn run_endpoint_client_timeout_reports_timed_out() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_delay(std::time::Duration::from_secs(2))
                .set_body_json(serde_json::json!({})),
        )
        .mount(&server)
        .await;
    let output = run(&[
        "run",
        "workflow",
        "--endpoint",
        &server.uri(),
        "--auth-token",
        "synthetic",
        "--timeout-ms",
        "100",
        "--output",
        "json",
    ]);
    assert_eq!(
        output.status.code(),
        Some(1),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("timed_out"));
    assert!(String::from_utf8_lossy(&output.stderr).contains("continues"));
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn run_endpoint_cancels_in_flight_request_without_timeout() {
    use std::time::{Duration, Instant};

    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_delay(Duration::from_secs(30)))
        .mount(&server)
        .await;
    let root = tempfile::tempdir().unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", root.path().canonicalize().unwrap())
        .env("NOKO_STATE_DIR", root.path().join("state"))
        .current_dir(root.path())
        .args([
            "run",
            "workflow",
            "--endpoint",
            &server.uri(),
            "--auth-token",
            "synthetic",
        ])
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    while server.received_requests().await.unwrap().is_empty() {
        if Instant::now() >= deadline || child.try_wait().unwrap().is_some() {
            let _ = child.kill();
            let _ = child.wait();
            panic!("remote request did not start");
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(
        Command::new("kill")
            .args(["-TERM", &child.id().to_string()])
            .status()
            .unwrap()
            .success()
    );
    let deadline = Instant::now() + Duration::from_secs(3);
    while child.try_wait().unwrap().is_none() {
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            panic!("remote request did not stop promptly after SIGTERM");
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    child.wait().unwrap();
}
