#![cfg(unix)]
use super::*;
use noko_adapter::workflow_plugin::data::DataConfig;
use noko_plugin::{
    invocation::PluginInvocationRegistry, lifecycle::PluginAdmission, manifest::Platform,
};
use noko_procrun::{
    CommandSpec, ProcessReport, ProcessRunner, ProcrunError, RunResult, ShutdownProof,
};
use noko_publicweb::{
    browser::{BrowserError, Mediator},
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse},
};
use noko_session::{AdapterError, PluginAuthoredContext, PluginExecutionRequest, PluginExecutor};
use noko_workflow::{
    model::{PluginId, WorkflowDefinition},
    plugin::AuthorizedPluginTarget,
};
use serde_json::{Value, json};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Dummy;
impl DataConfigProvider for Dummy {
    fn configuration(
        &self,
        _: &str,
        _: &PluginExecutionRequest,
    ) -> Result<DataConfig, AdapterError> {
        unreachable!()
    }
}
impl WorkflowCommand for Dummy {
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
#[derive(Clone)]
struct NoNetwork;
impl GuardedFetch for NoNetwork {
    fn fetch<'a>(
        &'a self,
        _: &'a str,
        _: &'a FetchOptions<'a>,
        _: &'a CancellationToken,
        _: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        unreachable!()
    }
}
#[derive(Clone)]
struct NoBrowser;
impl BrowserBridge for NoBrowser {
    fn render<'a, F: GuardedFetch + Sync>(
        &'a self,
        _: &'a str,
        _: Duration,
        _: usize,
        _: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<String, BrowserError>> + Send + 'a>> {
        unreachable!()
    }
}
struct Synthetic {
    started: tokio::sync::Notify,
    release: tokio::sync::Notify,
}
impl ProcessRunner for Synthetic {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        unreachable!()
    }
    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            assert!(!spec.inherit_env);
            assert!(spec.deadline.is_some());
            self.started.notify_one();
            let result = tokio::select! {
                () = cancel.cancelled() => Err(ProcrunError::Cancelled),
                () = self.release.notified() => Ok(RunResult { stdout: b"synthetic".to_vec(), stdout_retained_bytes: 9, ..Default::default() }),
            };
            ProcessReport {
                result,
                shutdown: ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}
fn fixture() -> (
    tempfile::TempDir,
    ServerBuiltinHost<NoNetwork, NoBrowser>,
    Arc<Synthetic>,
    PathBuf,
) {
    use std::os::unix::fs::PermissionsExt;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let exe = root.join("synthetic-executable");
    std::fs::write(&exe, b"fixture").unwrap();
    std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root).unwrap(),
    ));
    let runner = Arc::new(Synthetic {
        started: tokio::sync::Notify::new(),
        release: tokio::sync::Notify::new(),
    });
    let launch_root = root.clone();
    let grant = CommandGrant {
        executables: [exe.clone()].into(),
        working_roots: vec![root.clone()],
        base_directory: root.clone(),
        env_allowlist: ["SAFE".into()].into(),
        allow_templated_arguments: false,
        timeout_ceiling: Duration::from_secs(2),
        weight: 1,
    };
    let ports = BuiltinPorts {
        root: root.clone(),
        grants: [(
            ("origin".into(), WorkflowId::new("flow").unwrap()),
            WorkflowGrants {
                command: Some(grant),
                ..Default::default()
            },
        )]
        .into(),
        command: Some(CommandPorts {
            media_runner: None,
            runner: runner.clone(),
            pool: Arc::new(
                noko_sandbox::AdmissionPool::new(
                    &root.join("admission"),
                    1,
                    Duration::from_secs(5),
                    Duration::ZERO,
                )
                .unwrap(),
            ),
            lifecycle: Arc::new(CommandLifecycle::default()),
        }),
        data_config: Arc::new(Dummy),
        store,
        clock: Arc::new(noko_clock::SystemClock),
        fetcher: NoNetwork,
        browser: NoBrowser,
        discovery_providers: vec![],
        sdk_transport: Arc::new(noko_ai_agents::driver::httpturn::HttpxTransport::new()),
        sdk_allow_loopback_http: false,
        discovery_credentials: None,
        web_timeout_ceiling: Duration::from_secs(1),
        stores: vec![],
        admission: Arc::new(|| {
            Ok(
                PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None)
                    .unwrap(),
            )
        }),
        launch: Arc::new(move || PluginLaunchHost {
            app_root: launch_root.clone(),
            owner_home: launch_root.clone(),
            worker_executable: launch_root.join("unused"),
            api_url: None,
            build_runtime_parent: None,
            build_tools: BTreeMap::new(),
        }),
        bindings: Arc::new(Vec::new),
        commands: Arc::new(Dummy),
        registry: PluginInvocationRegistry::new(),
        timeout: Duration::from_secs(2),
    };
    (temp, ServerBuiltinHost::new(ports).unwrap(), runner, exe)
}
fn workflow() -> ValidatedWorkflow {
    ValidatedWorkflow {
        definition: WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"flow","nodes":[]})).unwrap(),
        )
        .unwrap(),
        steps: vec![],
        dynamic_child_step_budget: None,
    }
}
fn target() -> AuthorizedPluginTarget {
    AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/command-result").unwrap(),
    }
}

#[test]
fn web_collect_requires_the_selected_grant_origin() {
    let (_temp, mut host, _, _) = fixture();
    host.ports.grants.values_mut().next().unwrap().command = None;
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id":"flow", "nodes":[{"id":"web", "kind":"plugin", "pluginId":"noko/web-collect"}],
            "steps":[{"id":"s", "nodeId":"web"}]
        }))
        .unwrap(),
    )
    .unwrap();
    let actions = [noko_workflow::validate::ResolvedPluginAction {
        canonical_id: PluginId::new("noko/web-collect").unwrap(),
        package_id: "web".into(),
        action_name: "collect".into(),
        version: "1".into(),
        integrity_digest: "fixture".into(),
        manifest_root: "/fixture".into(),
        entrypoint: "/fixture/noko-web".into(),
        enabled: true,
    }];
    let workflow = noko_workflow::validate::DefaultValidator
        .validate(
            definition,
            &noko_workflow::validate::ValidationContext {
                catalog: &noko_workflow::validate::PluginCatalog {
                    allowed: [PluginId::new("noko/web-collect").unwrap()].into(),
                },
                actions: &actions,
            },
        )
        .unwrap();
    assert!(host.bind(&workflow).is_err());
    host.catalog_origins = Some([(WorkflowId::new("flow").unwrap(), "foreign".into())].into());
    assert!(host.bind(&workflow).is_err());
    host.catalog_origins = Some([(WorkflowId::new("flow").unwrap(), "origin".into())].into());
    assert!(host.bind(&workflow).is_ok());
}
fn request(cancel: CancellationToken) -> PluginExecutionRequest {
    PluginExecutionRequest {
        operation_id: "test".into(),
        input: json!({}),
        attachments: vec![],
        cancel,
    }
}
async fn invoke(
    adapter: &OwnedWorkflowPluginAdapter,
    config: &Value,
    cancel: CancellationToken,
) -> Result<noko_session::NodeOutcome, AdapterError> {
    adapter
        .execute_for_workflow(
            &target(),
            &request(cancel),
            PluginAuthoredContext {
                version: Some("1"),
                config: config.as_object(),
            },
            &WorkflowId::new("flow").unwrap(),
        )
        .await
}
#[tokio::test]
async fn host_command_grant_is_origin_scoped_and_retains_capacity() {
    let (_temp, mut host, runner, exe) = fixture();
    assert!(host.bind(&workflow()).is_err()); // Generic factories cannot prove origin.
    host.catalog_origins = Some([(WorkflowId::new("flow").unwrap(), "wrong".into())].into());
    assert!(host.bind(&workflow()).is_err());
    host.catalog_origins = Some([(WorkflowId::new("flow").unwrap(), "origin".into())].into());
    let key = ("origin".into(), WorkflowId::new("flow").unwrap());
    let grant = host.ports.grants.get_mut(&key).unwrap().command.take();
    let ungranted = host.bind(&workflow()).unwrap();
    assert!(
        invoke(
            &ungranted,
            &json!({"executable":exe}),
            CancellationToken::new()
        )
        .await
        .is_err()
    );
    host.ports.grants.get_mut(&key).unwrap().command = grant;
    let command_ports = host.ports.command.take();
    assert!(host.bind(&workflow()).is_err());
    host.ports.command = command_ports;
    let adapter = host.bind(&workflow()).unwrap();
    for config in [
        json!({"executable":"/disallowed"}),
        json!({"executable":exe,"environment":{"UNSAFE":"x"}}),
        json!({"executable":exe,"workingDirectory":"/"}),
        json!({"executable":exe,"arguments":["{{input.x}}"]}),
    ] {
        assert!(
            invoke(&adapter, &config, CancellationToken::new())
                .await
                .is_err()
        );
    }
    let config = json!({"executable":exe,"environment":{"SAFE":"x"}});
    let cancel = CancellationToken::new();
    let first = invoke(&adapter, &config, cancel.clone());
    tokio::pin!(first);
    tokio::select! { _ = runner.started.notified() => (), _ = &mut first => panic!("completed before cancellation") }
    assert!(
        invoke(&adapter, &config, CancellationToken::new())
            .await
            .is_err()
    );
    cancel.cancel();
    assert!(first.await.is_err());
    runner.release.notify_one();
    assert_eq!(
        invoke(&adapter, &config, CancellationToken::new())
            .await
            .unwrap()
            .output["stdout"],
        "synthetic"
    );
    assert!(
        adapter
            .execute_for_workflow(
                &target(),
                &request(CancellationToken::new()),
                PluginAuthoredContext {
                    version: None,
                    config: config.as_object()
                },
                &WorkflowId::new("other").unwrap()
            )
            .await
            .is_err()
    );
}

#[tokio::test]
async fn authored_speech_dispatch_posts_admitted_artifact_to_loopback() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (temp, mut host, _, _) = fixture();
    let root = temp.path().canonicalize().unwrap();
    std::fs::write(root.join("invented.wav"), b"invented-audio").unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut data = Vec::new();
        let mut buffer = [0; 4096];
        loop {
            let n = stream.read(&mut buffer).await.unwrap();
            assert!(n > 0);
            data.extend_from_slice(&buffer[..n]);
            if let Some(end) = data.windows(4).position(|w| w == b"\r\n\r\n") {
                let headers = String::from_utf8_lossy(&data[..end]);
                let length: usize = headers
                    .lines()
                    .find_map(|l| {
                        l.to_ascii_lowercase()
                            .strip_prefix("content-length:")
                            .and_then(|v| v.trim().parse().ok())
                    })
                    .unwrap();
                if data.len() >= end + 4 + length {
                    break;
                }
            }
        }
        let wire = String::from_utf8_lossy(&data);
        assert!(wire.starts_with("POST /v1/audio/transcriptions "));
        assert!(
            wire.to_ascii_lowercase()
                .contains("authorization: bearer invented-secret")
        );
        assert!(wire.contains("invented-audio"));
        assert!(wire.contains("fixture-model"));
        let body = r#"{"text":"invented transcript"}"#;
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            body.len(),
            body
        );
        stream.write_all(response.as_bytes()).await.unwrap();
    });
    let grant = host.ports.grants.values_mut().next().unwrap();
    grant.speech = Some(SpeechGrant {
        vendor: noko_ai_agents::core::Vendor::OpenAi,
        model: Some("fixture-model".into()),
        base_url: Some(format!("http://{addr}/v1")),
        credential: "invented-secret".into(),
        timeout: Duration::from_secs(2),
        artifact_roots: vec![root.clone()],
        artifacts: Default::default(),
    });
    host.catalog_origins = Some([(WorkflowId::new("flow").unwrap(), "origin".into())].into());
    let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({
        "id":"flow", "nodes":[{"id":"speech", "kind":"plugin", "pluginId":"noko/speech-to-text", "version":"1", "config":{"attachmentIndex":0}}],
        "steps":[{"id":"s", "nodeId":"speech"}]
    })).unwrap()).unwrap();
    let catalog = noko_workflow::validate::PluginCatalog {
        allowed: noko_plugin::catalog::BUILTIN_WORKFLOW_IDS
            .iter()
            .map(|id| PluginId::new(*id).unwrap())
            .collect(),
    };
    let workflow = noko_workflow::validate::DefaultValidator
        .validate(
            definition,
            &noko_workflow::validate::ValidationContext {
                catalog: &catalog,
                actions: &[],
            },
        )
        .unwrap();
    let adapter = host.bind(&workflow).unwrap();
    assert!(adapter.supports_step_timeout(
        &WorkflowId::new("flow").unwrap(),
        &super::command_tests::target()
    ));
    assert!(adapter.step_teardown_verified(
        &WorkflowId::new("flow").unwrap(),
        &super::command_tests::target()
    ));
    let target = workflow.steps[0].plugin_target.as_ref().unwrap();
    let node = &workflow.definition.authored().nodes[0];
    let noko_workflow::model::NodeKind::Plugin(plugin) = &node.kind else {
        panic!("expected plugin node")
    };
    let config = plugin.attributes.get("config").unwrap();
    let mut speech_request = request(CancellationToken::new());
    let projector = SpeechArtifactProjector {
        artifact_roots: vec![root.clone()],
    };
    let attachment = noko_session::Attachment {
        value: json!({"filePath": root.join("invented.wav"), "mimeType":"audio/wav"}),
    };
    speech_request
        .attachments
        .push(noko_session::AttachmentProjector::project(&projector, &attachment).unwrap());
    assert!(noko_session::PluginResolver::resolve(&adapter, target).is_ok());
    let outcome = adapter
        .execute_for_workflow(
            target,
            &speech_request,
            PluginAuthoredContext {
                version: Some("1"),
                config: config.as_object(),
            },
            &WorkflowId::new("flow").unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(outcome.output, json!({"text":"invented transcript"}));
    server.await.unwrap();
    speech_request.cancel.cancel();
    assert!(
        adapter
            .execute_for_workflow(
                target,
                &speech_request,
                PluginAuthoredContext {
                    version: Some("1"),
                    config: config.as_object()
                },
                &WorkflowId::new("flow").unwrap()
            )
            .await
            .is_err()
    );
    let bad = json!({"attachmentIndex":0, "apiKey":"invented"});
    assert!(
        adapter
            .execute_for_workflow(
                target,
                &request(CancellationToken::new()),
                PluginAuthoredContext {
                    version: Some("1"),
                    config: bad.as_object()
                },
                &WorkflowId::new("flow").unwrap()
            )
            .await
            .is_err()
    );
}

#[test]
fn speech_artifact_projector_rejects_unadmitted_paths_and_oversize() {
    use noko_session::{Attachment, AttachmentProjector};
    use std::os::unix::fs::symlink;
    let root = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let root_path = root.path().canonicalize().unwrap();
    let outside_path = outside.path().canonicalize().unwrap();
    std::fs::write(outside_path.join("outside.wav"), b"audio").unwrap();
    std::fs::write(root_path.join("valid.wav"), b"audio").unwrap();
    symlink(outside_path.join("outside.wav"), root_path.join("link.wav")).unwrap();
    let large = std::fs::File::create(root_path.join("large.wav")).unwrap();
    large.set_len(25_000_001).unwrap();
    let projector = SpeechArtifactProjector {
        artifact_roots: vec![root_path.clone()],
    };
    let attachment = |path: PathBuf| Attachment {
        value: json!({"filePath":path,"mimeType":"audio/wav"}),
    };
    assert!(
        projector
            .project(&attachment(root_path.join("valid.wav")))
            .is_ok()
    );
    for path in [
        outside_path.join("outside.wav"),
        root_path.join("../outside.wav"),
        root_path.join("link.wav"),
        root_path.join("large.wav"),
    ] {
        assert!(projector.project(&attachment(path)).is_err());
    }
}

#[path = "command_tests/speech_dispatch_tests.rs"]
mod speech_dispatch_tests;

#[path = "command_tests/media_dispatch_tests.rs"]
mod media_dispatch_tests;

#[path = "command_tests/custody_tests.rs"]
mod custody_tests;

#[path = "command_tests/home_assistant_tests.rs"]
mod home_assistant_tests;

#[path = "command_tests/apple_say_smoke.rs"]
mod apple_say_smoke;

#[cfg(target_os = "linux")]
#[path = "command_tests/audio_dispatch_tests.rs"]
mod audio_dispatch_tests;
#[cfg(target_os = "linux")]
#[path = "command_tests/media_container_fixture.rs"]
mod media_container_fixture;
#[path = "command_tests/video_dispatch_tests.rs"]
#[cfg(target_os = "linux")]
mod video_dispatch_tests;

#[cfg(target_os = "macos")]
#[path = "command_tests/create_production_tests.rs"]
mod create_production_tests;

#[path = "command_tests/git_commit_tests.rs"]
mod git_commit_tests;

#[path = "command_tests/media_http_provider_tests.rs"]
mod media_http_provider_tests;
