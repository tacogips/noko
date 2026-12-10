use super::input;
use crate::composition::{
    Composition,
    execution::{
        build::{BuildError, LocalExecutionConfig, build_with_actions},
        host_overrides::{HostOverrides, InboundGrant},
        owner::local_owner,
        resolve::{self, WorkflowRef},
    },
    session_store::LocalSessionStore,
};
use noko_graphql::execution::{
    LaunchControls, RerunSessionInput, TrustedInboundEvent, TrustedInboundReply,
};
use noko_registry::catalog::WorkflowScope;
use noko_server::builtin_execution::{
    ChatReplyAuthority, OutboundConnector, OutboundMessage, OutboundResult,
};
use noko_session::AdapterFuture;
use std::{
    os::unix::fs::PermissionsExt,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};

#[derive(Default)]
struct Connector(AtomicUsize);
impl OutboundConnector for Connector {
    fn send<'a>(&'a self, _: &'a OutboundMessage) -> AdapterFuture<'a, OutboundResult> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(OutboundResult::Delivered)
        })
    }
}

async fn fixture(
    grant: bool,
) -> (
    tempfile::TempDir,
    super::LocalExecution,
    TrustedInboundEvent,
    Arc<Connector>,
) {
    fixture_inner(grant, false).await
}

async fn fixture_inner(
    grant: bool,
    router: bool,
) -> (
    tempfile::TempDir,
    super::LocalExecution,
    TrustedInboundEvent,
    Arc<Connector>,
) {
    let (temp, execution, event, connector) = try_fixture_inner(grant, router).await;
    (temp, execution.unwrap(), event, connector)
}

async fn try_fixture_inner(
    grant: bool,
    router: bool,
) -> (
    tempfile::TempDir,
    Result<super::LocalExecution, BuildError>,
    TrustedInboundEvent,
    Arc<Connector>,
) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let home = root.join("home");
    let cwd = root.join("work");
    let app_root = root.join("app");
    for path in [&home, &cwd, &app_root] {
        std::fs::create_dir(path).unwrap();
    }
    std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let workflow = cwd.join("fixture");
    std::fs::create_dir(&workflow).unwrap();
    let node = if router {
        serde_json::json!({"id":"n", "kind":"plugin", "pluginId":"noko/chat-persona-router", "version":"1", "config":{"personas":[{"id":"alpha"},{"id":"beta"}], "defaultPersonaId":"alpha"}})
    } else {
        serde_json::json!({"id":"n", "kind":"plugin", "pluginId":"noko/chat-reply-worker", "version":"1", "config":{"textTemplate":"Synthetic reply"}})
    };
    std::fs::write(
        workflow.join("workflow.json"),
        serde_json::json!({"id":"fixture", "nodes":[node], "steps":[{"id":"s", "nodeId":"n"}]})
            .to_string(),
    )
    .unwrap();
    let ctx = Composition {
        parity_overrides: Default::default(),
        env: Default::default(),
        home,
        cwd: cwd.clone(),
        app_root: app_root.clone(),
        executable: root.join("noko"),
    };
    let selected = resolve::resolve(
        WorkflowRef::Path(workflow.clone()),
        &cwd,
        &app_root,
        WorkflowScope::Auto,
    )
    .unwrap();
    let reply = TrustedInboundReply {
        destination: "room-a".into(),
        capability: "cap-a".into(),
    };
    let event = TrustedInboundEvent {
        origin: selected.origin.clone(),
        workflow_id: selected.id.clone(),
        receipt: "receipt-a".into(),
        caller: local_owner().id().to_string(),
        tenant: "tenant-a".into(),
        scope: "room-a".into(),
        text: "beta".into(),
        personas: if router {
            vec![
                noko_graphql::execution::TrustedInboundPersona {
                    id: "alpha".into(),
                    scope: "room-a".into(),
                },
                noko_graphql::execution::TrustedInboundPersona {
                    id: "beta".into(),
                    scope: "room-a".into(),
                },
            ]
        } else {
            vec![]
        },
        reply: Some(reply.clone()),
    };
    let connector = Arc::new(Connector::default());
    let overrides = HostOverrides {
        inbound: Some(InboundGrant {
            persona_router: (router && grant).then(|| {
                noko_server::builtin_execution::PersonaRouterAuthority {
                    caller: event.caller.clone(),
                    tenant: event.tenant.clone(),
                    scope: event.scope.clone(),
                    personas: ["alpha".into(), "beta".into()].into(),
                }
            }),
            chat_reply: grant.then(|| ChatReplyAuthority {
                caller: event.caller.clone(),
                tenant: event.tenant.clone(),
                scope: event.scope.clone(),
                receipt: event.receipt.clone(),
                reply,
                connector: connector.clone(),
            }),
        }),
        ..Default::default()
    };
    if router && grant {
        let grants = super::super::host::grants_with_inbound(
            &ctx,
            &Default::default(),
            selected.origin.clone(),
            selected.id.clone(),
            &app_root.join("artifacts"),
            false,
            overrides.inbound.as_ref(),
        )
        .await
        .unwrap();
        let grant = grants
            .get(&(selected.origin.clone(), selected.id.clone()))
            .unwrap();
        assert!(grant.persona_router.is_some());
        assert!(
            grant
                .caller_ceiling
                .iter()
                .any(|scope| scope == "noko/chat-persona-router")
        );
    }
    let store = LocalSessionStore::open(Some(&root.join("sessions")), &ctx).unwrap();
    let execution = build_with_actions(
        &ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: cwd,
            store,
            artifact_root: app_root.join("artifacts"),
            scenario: None,
            workflow_ref: WorkflowRef::Path(workflow),
            scope: WorkflowScope::Auto,
        },
        vec![],
        &["noko/chat-reply-worker", "noko/chat-persona-router"],
        &overrides,
        Some(selected),
    )
    .await
    .map(|(execution, _, _)| execution);
    assert!(!app_root.join("native-state").exists());
    (temp, execution, event, connector)
}

#[tokio::test]
async fn inbound_persona_router_without_grant_is_rejected() {
    let (_temp, execution, _event, connector) = try_fixture_inner(false, true).await;
    let Err(BuildError::Rejected(rejection)) = execution else {
        panic!("router workflow without a grant must be rejected");
    };
    assert_eq!(rejection.code, "PERSONA_ROUTER_UNAVAILABLE");
    assert_eq!(connector.0.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn inbound_persona_router_with_grant_is_admitted() {
    let (_temp, execution, _event, _connector) = try_fixture_inner(true, true).await;
    assert!(
        execution.is_ok(),
        "a trusted router grant must pass admission"
    );
}

#[tokio::test]
async fn inbound_launch_binds_chat_reply_for_exact_receipt() {
    let (_temp, execution, event, connector) = fixture(true).await;
    let mut wrong_receipt = event.clone();
    wrong_receipt.receipt = "receipt-b".into();
    let rejected = execution
        .launch_inbound(input(), wrong_receipt, LaunchControls::default())
        .await;
    let rejection = rejected.err().expect("wrong receipt must be rejected");
    assert_eq!(rejection.code, "INVALID_EXECUTION");
    assert_eq!(
        rejection.message,
        "Trusted built-in configuration unavailable"
    );
    assert_eq!(connector.0.load(Ordering::SeqCst), 0);
    let result = execution
        .launch_inbound(input(), event, LaunchControls::default())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    assert_eq!(connector.0.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn inbound_launch_without_reply_has_no_authority() {
    let (_temp, execution, event, connector) = fixture(false).await;
    let rejection = execution
        .launch_inbound(input(), event, LaunchControls::default())
        .await
        .err()
        .expect("reply without authority must fail");
    assert_eq!(rejection.code, "EXECUTION_FAILED");
    assert_eq!(rejection.message, "Workflow execution failed");
    assert_eq!(connector.0.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn inbound_launch_rejects_foreign_caller() {
    let (_temp, execution, mut event, connector) = fixture(true).await;
    event.caller = "foreign".into();
    let rejection = execution
        .launch_inbound(input(), event, LaunchControls::default())
        .await
        .err()
        .unwrap();
    assert_eq!(rejection.code, "INVALID_EXECUTION");
    assert_eq!(
        rejection.message,
        "Inbound event does not match the local execution"
    );
    assert_eq!(connector.0.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn inbound_launch_rejects_foreign_workflow() {
    let (_temp, execution, mut event, connector) = fixture(true).await;
    event.workflow_id = noko_workflow::model::WorkflowId::new("other").unwrap();
    let rejection = execution
        .launch_inbound(input(), event, LaunchControls::default())
        .await
        .err()
        .expect("a mismatched workflow must be rejected");
    assert_eq!(rejection.code, "INVALID_EXECUTION");
    assert_eq!(
        rejection.message,
        "Inbound event does not match the local execution"
    );
    assert_eq!(connector.0.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn replayed_dispatch_has_no_reply_authority() {
    let (_temp, execution, event, connector) = fixture(true).await;
    let launched = execution
        .launch_inbound(input(), event.clone(), LaunchControls::default())
        .await
        .unwrap();
    assert_eq!(launched.status, "completed");
    let rerun = execution
        .rerun(RerunSessionInput {
            workflow_id: "fixture".into(),
            session_id: launched.session_id,
            step_id: "s".into(),
            manager_session_id: None,
        })
        .await
        .expect("rerun must start without inheriting reply authority");
    assert_eq!(rerun.status.as_deref(), Some("failed"));
    assert_eq!(connector.0.load(Ordering::SeqCst), 1);
    let replay = execution
        .launch_inbound(input(), event, LaunchControls::default())
        .await
        .err()
        .expect("a delivered receipt cannot be claimed again");
    assert_eq!(replay.code, "INBOUND_RECEIPT_DUPLICATE");
    assert_eq!(connector.0.load(Ordering::SeqCst), 1);
}

async fn build_fixture(
    name: &str,
    scenario: Option<&str>,
) -> (tempfile::TempDir, Result<super::LocalExecution, BuildError>) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let home = root.join("home");
    let cwd = root.join("work");
    let app_root = root.join("app");
    for path in [&home, &cwd, &app_root] {
        std::fs::create_dir(path).unwrap();
    }
    std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let ctx = Composition {
        parity_overrides: Default::default(),
        env: Default::default(),
        home,
        cwd: cwd.clone(),
        app_root: app_root.clone(),
        executable: root.join("noko"),
    };
    let store = LocalSessionStore::open(Some(&root.join("sessions")), &ctx).unwrap();
    let workflow = if name == "unadmitted" {
        let workflow = root.join("unadmitted");
        std::fs::create_dir(&workflow).unwrap();
        std::fs::write(
            workflow.join("workflow.json"),
            serde_json::json!({
                "id":"unadmitted", "nodes":[{"id":"n", "nodeFile":"node.json"}],
                "steps":[{"id":"s", "nodeId":"n"}]
            })
            .to_string(),
        )
        .unwrap();
        std::fs::write(workflow.join("node.json"), serde_json::json!({
            "nodeType":"container", "container":{"runtime":"docker", "image":"fixture:latest", "command":["/bin/echo", "hello"]}
        }).to_string()).unwrap();
        workflow
    } else {
        std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/run")
            .join(name)
    };
    let result = crate::composition::execution::build::build(
        &ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: cwd,
            store,
            artifact_root: app_root.join("artifacts"),
            scenario: scenario.map(|s| workflow.join(s)),
            workflow_ref: WorkflowRef::Path(workflow),
            scope: WorkflowScope::Auto,
        },
    )
    .await;
    (temp, result)
}

#[tokio::test]
async fn native_nodes_wired_into_local_build() {
    let (_temp, result) = build_fixture("container_node", None).await;
    assert!(matches!(result, Err(BuildError::Container(_))));
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    for dir in ["home", "work", "app", "bin", "workflow"] {
        std::fs::create_dir(root.join(dir)).unwrap();
    }
    std::fs::set_permissions(root.join("app"), std::fs::Permissions::from_mode(0o700)).unwrap();
    let docker = root.join("bin/docker");
    std::fs::write(&docker, "#!/bin/sh\nexit 0\n").unwrap();
    std::fs::set_permissions(&docker, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::write(root.join("workflow/workflow.json"), r#"{"id":"fixture","nodes":[{"id":"n","nodeFile":"node.json"}],"steps":[{"id":"s","nodeId":"n"}]}"#).unwrap();
    std::fs::write(root.join("workflow/node.json"), r#"{"nodeType":"container","container":{"runtime":"default","command":["/bin/echo","hello"]}}"#).unwrap();
    let ctx = Composition {
        parity_overrides: Default::default(),
        env: [
            (
                "PATH".into(),
                root.join("bin").to_string_lossy().into_owned(),
            ),
            ("NOKO_DEFAULT_CONTAINER_RUNTIME".into(), "docker".into()),
            (
                "NOKO_DEFAULT_CONTAINER_IMAGE".into(),
                "fixture:latest".into(),
            ),
        ]
        .into(),
        home: root.join("home"),
        cwd: root.join("work"),
        app_root: root.join("app"),
        executable: root.join("noko"),
    };
    let store = LocalSessionStore::open(Some(&root.join("guard-sessions")), &ctx).unwrap();
    let guarded = build_with_actions(
        &ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: ctx.cwd.clone(),
            store,
            artifact_root: ctx.app_root.join("artifacts"),
            scenario: None,
            workflow_ref: WorkflowRef::Path(root.join("workflow")),
            scope: WorkflowScope::Auto,
        },
        vec![],
        &[],
        &HostOverrides {
            container_inventory_runner: Some(Arc::new(
                crate::composition::execution::host_overrides::FixtureImageProbe,
            )),
            ..Default::default()
        },
        None,
    )
    .await;
    // A selected Docker engine is admitted on macOS; Linux needs a broker.
    if cfg!(target_os = "macos") {
        assert!(guarded.is_ok(), "{:?}", guarded.err());
    } else {
        assert!(matches!(
            guarded,
            Err(BuildError::Container(
                crate::composition::execution::container::ContainerPrecheckError::NativeNotAdmitted
            ))
        ));
    }
    drop(guarded);
    let store = LocalSessionStore::open(Some(&root.join("sessions")), &ctx).unwrap();
    let overrides = HostOverrides {
        native_test_runner: Some(Arc::new(FakeNativeRunner)),
        container_inventory_runner: Some(Arc::new(
            crate::composition::execution::host_overrides::FixtureImageProbe,
        )),
        ..Default::default()
    };
    let (execution, _, _) = build_with_actions(
        &ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: ctx.cwd.clone(),
            store,
            artifact_root: ctx.app_root.join("artifacts"),
            scenario: None,
            workflow_ref: WorkflowRef::Path(root.join("workflow")),
            scope: WorkflowScope::Auto,
        },
        vec![],
        &[],
        &overrides,
        None,
    )
    .await
    .unwrap();
    assert!(execution.native_lifecycle.is_some());
    assert!(root.join("app/admission-pool").exists());
}

struct FakeNativeRunner;

#[tokio::test]
async fn node_file_container_storage_policy_is_checked_before_dispatch() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    for dir in ["home", "work", "app", "bin", "workflow"] {
        std::fs::create_dir(root.join(dir)).unwrap();
    }
    std::fs::set_permissions(root.join("app"), std::fs::Permissions::from_mode(0o700)).unwrap();
    let docker = root.join("bin/docker");
    std::fs::write(&docker, "#!/bin/sh\nexit 0\n").unwrap();
    std::fs::set_permissions(&docker, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::write(root.join("workflow/workflow.json"), r#"{"id":"fixture","nodes":[{"id":"n","nodeFile":"node.json"}],"steps":[{"id":"s","nodeId":"n"}]}"#).unwrap();
    std::fs::write(root.join("workflow/node.json"), r#"{"nodeType":"container","container":{"runtime":"default","command":["/bin/echo","hello"]}}"#).unwrap();
    let ctx = Composition {
        parity_overrides: Default::default(),
        env: [
            (
                "PATH".into(),
                root.join("bin").to_string_lossy().into_owned(),
            ),
            ("NOKO_DEFAULT_CONTAINER_RUNTIME".into(), "docker".into()),
            (
                "NOKO_DEFAULT_CONTAINER_IMAGE".into(),
                "fixture:latest".into(),
            ),
            ("NOKO_CONTAINER_MIN_FREE_MIB".into(), "invalid".into()),
        ]
        .into(),
        home: root.join("home"),
        cwd: root.join("work"),
        app_root: root.join("app"),
        executable: root.join("noko"),
    };
    let store = LocalSessionStore::open(Some(&root.join("sessions")), &ctx).unwrap();
    let result = build_with_actions(
        &ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: ctx.cwd.clone(),
            store,
            artifact_root: ctx.app_root.join("artifacts"),
            scenario: None,
            workflow_ref: WorkflowRef::Path(root.join("workflow")),
            scope: WorkflowScope::Auto,
        },
        vec![],
        &[],
        &HostOverrides {
            container_inventory_runner: Some(Arc::new(
                crate::composition::execution::host_overrides::FixtureImageProbe,
            )),
            ..Default::default()
        },
        None,
    )
    .await;
    assert!(matches!(
        result,
        Err(BuildError::Container(
            crate::composition::execution::container::ContainerPrecheckError::StoragePolicy(_)
        ))
    ));
}

impl noko_procrun::ProcessRunner for FakeNativeRunner {
    fn run<'a>(
        &'a self,
        _: noko_procrun::CommandSpec,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async { Ok(noko_procrun::RunResult::default()) })
    }
}

#[tokio::test]
async fn plain_launch_unchanged_without_container_nodes() {
    let (temp, result) = build_fixture("simple", Some("scenario.json")).await;
    let mut request = input();
    request.workflow_name = "simple".into();
    let result = result
        .unwrap()
        .launch(request, LaunchControls::default())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    assert!(!temp.path().join("app/admission-pool").exists());
}
