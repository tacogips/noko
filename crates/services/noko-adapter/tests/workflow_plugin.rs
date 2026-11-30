#![cfg(target_os = "macos")]

use noko_adapter::workflow_plugin::{
    BuiltinWorkflow, WorkflowBinding, WorkflowCommand, WorkflowCommandRequest,
    WorkflowPluginAdapter,
};
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::{MANIFEST_FILE, Platform},
    registry::PluginStore,
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    PluginExecutor, PluginResolver, ProjectedAttachment,
};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs,
    os::unix::{fs::PermissionsExt, net::UnixListener},
    path::PathBuf,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

struct Ports;
impl WorkflowCommand for Ports {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        request: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        let message = request
            .input
            .as_str()
            .ok_or_else(|| AdapterError("invalid input".into()))?;
        Ok(vec![
            request.operation_id.clone(),
            message.to_owned(),
            request.attachments[0]
                .value
                .as_str()
                .ok_or_else(|| AdapterError("invalid attachment".into()))?
                .to_owned(),
        ])
    }
    fn output(&self, _: &AuthorizedPluginTarget, stdout: &[u8]) -> Result<Value, AdapterError> {
        serde_json::from_slice(stdout).map_err(|_| AdapterError("invalid output".into()))
    }
}
impl BuiltinWorkflow for Ports {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move { Ok(NodeOutcome { output: json!(id) }) })
    }
}
struct Fixture {
    base: PathBuf,
    store: PluginStore,
    admission: PluginAdmission,
    registry: PluginInvocationRegistry,
    host: PluginLaunchHost,
    _socket: UnixListener,
    bindings: Vec<WorkflowBinding>,
    target: AuthorizedPluginTarget,
}
impl Fixture {
    fn new() -> Self {
        Self::with_program(
            "#!/bin/sh\nprintf '{\"operation\":\"%s\",\"input\":\"%s\",\"attachment\":\"%s\"}' \"$1\" \"$2\" \"$3\"\n",
        )
    }

    fn with_program(script: &str) -> Self {
        let base = std::path::Path::new("/tmp").join(format!(
            "nwp-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        fs::create_dir(&base).unwrap();
        let base = base.canonicalize().unwrap();
        let app = base.join("app");
        let owner = base.join("owner");
        let root = base.join("source");
        fs::create_dir_all(app.join("plugin")).unwrap();
        fs::create_dir(&owner).unwrap();
        fs::create_dir_all(root.join("bin")).unwrap();
        let socket = UnixListener::bind(app.join("plugin/plugin-api.sock")).unwrap();
        let worker = base.join("noko");
        fs::write(&worker, "#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(&worker, fs::Permissions::from_mode(0o700)).unwrap();
        let program = root.join("bin/run");
        fs::write(&program, script).unwrap();
        fs::set_permissions(&program, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(root.join(MANIFEST_FILE), "id = \"fixture\"\nname = \"Fixture\"\nversion = \"1.0.0\"\n[[actions]]\nname = \"run\"\nexecutable = \"bin/run\"\nworkflow_ids = [\"noko/fixture-run\"]\nsandbox = \"seatbelt\"\n").unwrap();
        let store = PluginStore::create(&base.join("private")).unwrap();
        let admission =
            PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap();
        let record = PluginLifecycle::new(&store, &admission)
            .link(&root, "2025-01-02T03:04:05Z".parse().unwrap())
            .unwrap();
        let target = AuthorizedPluginTarget::ManifestAction {
            package_id: "fixture".into(),
            action_name: "run".into(),
            version: "1.0.0".into(),
            integrity_digest: record.manifest_digest().to_string(),
        };
        Self {
            base,
            store,
            admission,
            registry: PluginInvocationRegistry::new(),
            host: PluginLaunchHost {
                app_root: app,
                owner_home: owner,
                worker_executable: worker,
                api_url: None,
                build_runtime_parent: None,
                build_tools: BTreeMap::new(),
            },
            _socket: socket,
            bindings: vec![WorkflowBinding {
                workflow: "noko/fixture-run".into(),
                package: "fixture".into(),
                action: "run".into(),
            }],
            target,
        }
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.base);
    }
}
fn request() -> PluginExecutionRequest {
    PluginExecutionRequest {
        operation_id: "op-1".into(),
        input: json!("hello"),
        attachments: vec![ProjectedAttachment {
            value: json!("safe"),
        }],
        cancel: CancellationToken::new(),
    }
}

struct StdinPorts;
impl WorkflowCommand for StdinPorts {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        panic!("stdin projection must not use legacy arguments")
    }

    fn project(
        &self,
        target: &AuthorizedPluginTarget,
        request: &PluginExecutionRequest,
        authored: PluginAuthoredContext<'_>,
    ) -> Result<WorkflowCommandRequest, AdapterError> {
        assert!(
            matches!(target, AuthorizedPluginTarget::ManifestAction { package_id, action_name, version, .. } if package_id == "fixture" && action_name == "run" && version == "1.0.0")
        );
        assert_eq!(authored.version, Some("authored-v"));
        assert_eq!(
            authored.config.and_then(|c| c.get("control")),
            Some(&json!("bound"))
        );
        assert_eq!(request.operation_id, "op-1");
        assert_eq!(request.attachments[0].value, json!("safe"));
        Ok(WorkflowCommandRequest {
            arguments: vec!["fixed".into()],
            stdin: Some(request.input.as_str().unwrap().as_bytes().to_vec()),
        })
    }

    fn output(&self, _: &AuthorizedPluginTarget, stdout: &[u8]) -> Result<Value, AdapterError> {
        Ok(json!(std::str::from_utf8(stdout).unwrap()))
    }
}

#[tokio::test]
async fn authorized_stdin_projection_preserves_bytes_and_fails_closed() {
    let f = Fixture::with_program(
        "#!/bin/sh\n[ \"$#\" -eq 1 ] && [ \"$1\" = fixed ] || exit 3\nprintf spawned > \"$NOKO_PLUGIN_STATE_DIR/marker\"\n/bin/cat\n",
    );
    let stores = [&f.store];
    let ports = Ports;
    let adapter = WorkflowPluginAdapter {
        stores: &stores,
        admission: &f.admission,
        registry: &f.registry,
        host: &f.host,
        bindings: &f.bindings,
        commands: &StdinPorts,
        builtins: &ports,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(10),
    };
    let config = serde_json::Map::from_iter([(String::from("control"), json!("bound"))]);
    let authored = PluginAuthoredContext {
        version: Some("authored-v"),
        config: Some(&config),
    };
    let plugin = noko_plugin::manifest::PluginId::parse("fixture").unwrap();
    let marker = f.store.paths(&plugin).state.join("marker");
    let mut req = request();
    let payload = "synthetic\nbytes with spaces\n";
    req.input = json!(payload);
    let output = adapter
        .execute_authored(&f.target, &req, authored)
        .await
        .unwrap();
    assert_eq!(output.output, json!(payload));
    assert_eq!(fs::read(&marker).unwrap(), b"spawned");
    fs::remove_file(&marker).unwrap();

    let mut wrong = f.target.clone();
    if let AuthorizedPluginTarget::ManifestAction {
        integrity_digest, ..
    } = &mut wrong
    {
        *integrity_digest = "0".repeat(64);
    }
    assert!(
        adapter
            .execute_authored(&wrong, &req, authored)
            .await
            .is_err()
    );
    assert!(!marker.exists());
    req.input = json!("x".repeat(noko_plugin::launcher::MAX_ACTION_STDIN_BYTES + 1));
    assert!(
        adapter
            .execute_authored(&f.target, &req, authored)
            .await
            .is_err()
    );
    assert!(!marker.exists());
    req.cancel.cancel();
    assert!(
        adapter
            .execute_authored(&f.target, &req, authored)
            .await
            .is_err()
    );
    assert!(!marker.exists());
}

#[tokio::test]
async fn real_registry_and_confined_action_keep_request_data() {
    let f = Fixture::new();
    let stores = [&f.store];
    let ports = Ports;
    let adapter = WorkflowPluginAdapter {
        stores: &stores,
        admission: &f.admission,
        registry: &f.registry,
        host: &f.host,
        bindings: &f.bindings,
        commands: &ports,
        builtins: &ports,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(10),
    };
    adapter.resolve(&f.target).unwrap();
    let output = adapter.execute(&f.target, &request()).await.unwrap();
    assert_eq!(
        output.output,
        json!({"operation":"op-1", "input":"hello", "attachment":"safe"})
    );
}

#[tokio::test]
async fn commitments_and_cancel_fail_closed() {
    let f = Fixture::new();
    let stores = [&f.store];
    let ports = Ports;
    let adapter = WorkflowPluginAdapter {
        stores: &stores,
        admission: &f.admission,
        registry: &f.registry,
        host: &f.host,
        bindings: &f.bindings,
        commands: &ports,
        builtins: &ports,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(10),
    };
    let mut wrong = f.target.clone();
    if let AuthorizedPluginTarget::ManifestAction { version, .. } = &mut wrong {
        *version = "2.0.0".into();
    }
    assert!(adapter.resolve(&wrong).is_err());
    let req = request();
    req.cancel.cancel();
    assert!(adapter.execute(&f.target, &req).await.is_err());
    let mut malformed = request();
    malformed.input = json!({});
    assert!(adapter.execute(&f.target, &malformed).await.is_err());
}

#[tokio::test]
async fn builtin_dispatch_and_changed_commitment_or_alias_fail_closed() {
    let f = Fixture::new();
    let stores = [&f.store];
    let ports = Ports;
    let adapter = WorkflowPluginAdapter {
        stores: &stores,
        admission: &f.admission,
        registry: &f.registry,
        host: &f.host,
        bindings: &f.bindings,
        commands: &ports,
        builtins: &ports,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(10),
    };
    let builtin = AuthorizedPluginTarget::BuiltIn {
        canonical_id: noko_workflow::model::PluginId::new("noko/json-route").unwrap(),
    };
    assert_eq!(
        adapter.execute(&builtin, &request()).await.unwrap().output,
        json!("noko/json-route")
    );
    let mut changed = f.target.clone();
    if let AuthorizedPluginTarget::ManifestAction {
        integrity_digest, ..
    } = &mut changed
    {
        *integrity_digest = "0".repeat(64);
    }
    assert!(adapter.resolve(&changed).is_err());
    let bad_binding = [WorkflowBinding {
        workflow: "noko/json-route".into(),
        package: "fixture".into(),
        action: "run".into(),
    }];
    let bad_adapter = WorkflowPluginAdapter {
        bindings: &bad_binding,
        ..adapter
    };
    assert!(bad_adapter.resolve(&f.target).is_err());
    let valid_adapter = WorkflowPluginAdapter {
        bindings: &f.bindings,
        ..bad_adapter
    };
    fs::write(f.base.join("source").join(MANIFEST_FILE), "changed").unwrap();
    assert!(valid_adapter.resolve(&f.target).is_err());
}

#[tokio::test]
async fn launcher_preserves_typed_cancellation() {
    use noko_plugin::{
        launcher::{AuthorizedAction, PluginLaunchError, PluginLaunchOptions, PluginLauncher},
        resolution::{PluginResolver as RegistryResolver, ResolvedWorkflowAction},
    };
    let f = Fixture::new();
    let stores = [&f.store];
    let resolved = match RegistryResolver::new(&stores, &f.admission)
        .resolve("noko/fixture-run")
        .unwrap()
    {
        ResolvedWorkflowAction::External(action) => action,
        _ => panic!("expected external action"),
    };
    let AuthorizedPluginTarget::ManifestAction {
        version,
        integrity_digest,
        action_name,
        ..
    } = &f.target
    else {
        panic!("expected manifest target")
    };
    let target = AuthorizedAction {
        workflow: resolved.workflow_id(),
        plugin: resolved.plugin_id(),
        action: action_name,
        version,
        manifest_digest: integrity_digest,
        executable: resolved.pinned_executable(),
        resolved: &resolved,
    };
    let cancel = CancellationToken::new();
    cancel.cancel();
    let launcher = PluginLauncher::new(&f.registry, &stores, &f.admission, &f.host);
    assert!(matches!(
        launcher
            .run_authorized_action(
                &target,
                PluginLaunchOptions::isolated(Duration::from_secs(2)),
                cancel
            )
            .await,
        Err(PluginLaunchError::Cancelled)
    ));
}

#[tokio::test]
async fn replacing_executable_after_resolution_is_rejected() {
    use noko_plugin::{
        launcher::{AuthorizedAction, PluginLaunchError, PluginLaunchOptions, PluginLauncher},
        resolution::{PluginResolver as RegistryResolver, ResolvedWorkflowAction},
    };
    let f = Fixture::new();
    let stores = [&f.store];
    let resolved = match RegistryResolver::new(&stores, &f.admission)
        .resolve("noko/fixture-run")
        .unwrap()
    {
        ResolvedWorkflowAction::External(action) => action,
        _ => panic!("expected external action"),
    };
    let AuthorizedPluginTarget::ManifestAction {
        version,
        integrity_digest,
        action_name,
        ..
    } = &f.target
    else {
        panic!("expected manifest target")
    };
    let target = AuthorizedAction {
        workflow: resolved.workflow_id(),
        plugin: resolved.plugin_id(),
        action: action_name,
        version,
        manifest_digest: integrity_digest,
        executable: resolved.pinned_executable(),
        resolved: &resolved,
    };
    let executable = f.base.join("source/bin/run");
    fs::rename(&executable, f.base.join("source/bin/old")).unwrap();
    fs::write(&executable, "#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    let launcher = PluginLauncher::new(&f.registry, &stores, &f.admission, &f.host);
    assert!(matches!(
        launcher
            .run_authorized_action(
                &target,
                PluginLaunchOptions::isolated(Duration::from_secs(2)),
                CancellationToken::new()
            )
            .await,
        Err(PluginLaunchError::EntryUnavailable)
    ));
}

#[tokio::test]
async fn cancellation_revokes_running_action_and_reaps_child() {
    use noko_plugin::auth::HttpBearerDispatch;
    let f = Fixture::new();
    let program = f.base.join("source/bin/run");
    fs::write(&program, "#!/bin/sh\numask 077\nprintf '%s' \"$NOKO_PLUGIN_AUTH_TOKEN\" > \"$NOKO_PLUGIN_STATE_DIR/token\"\nprintf '%s' \"$$\" > \"$NOKO_PLUGIN_STATE_DIR/pid\"\nwhile :; do /bin/sleep 1; done\n").unwrap();
    let stores = [&f.store];
    let ports = Ports;
    let adapter = WorkflowPluginAdapter {
        stores: &stores,
        admission: &f.admission,
        registry: &f.registry,
        host: &f.host,
        bindings: &f.bindings,
        commands: &ports,
        builtins: &ports,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(10),
    };
    let plugin = noko_plugin::manifest::PluginId::parse("fixture").unwrap();
    let state = f.store.paths(&plugin).state;
    let req = request();
    let cancel = req.cancel.clone();
    let inspect = async {
        let (token, pid) = tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                if let (Ok(token), Ok(pid)) = (
                    fs::read_to_string(state.join("token")),
                    fs::read_to_string(state.join("pid")),
                ) && token.trim().len() == 52
                    && pid.parse::<u32>().is_ok()
                {
                    break (token, pid);
                }
                tokio::time::sleep(Duration::from_millis(15)).await;
            }
        })
        .await
        .unwrap();
        let principal = match f
            .registry
            .dispatch_http_bearer(Some(token.trim()), std::time::Instant::now())
        {
            HttpBearerDispatch::Plugin(principal) => principal,
            _ => panic!("invocation not authenticated"),
        };
        cancel.cancel();
        (principal, pid)
    };
    let (result, (principal, pid)) = tokio::join!(adapter.execute(&f.target, &req), inspect);
    assert!(result.is_err());
    assert!(principal.context(std::time::Instant::now()).is_err());
    let status = std::process::Command::new("/bin/kill")
        .args(["-0", pid.trim()])
        .status()
        .unwrap();
    assert!(!status.success());
}

#[path = "workflow_plugin/trusted_launch.rs"]
mod trusted_launch;

#[path = "workflow_plugin/time_signal.rs"]
mod time_signal;
