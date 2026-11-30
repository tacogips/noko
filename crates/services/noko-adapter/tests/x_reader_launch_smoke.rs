#![cfg(all(target_os = "macos", target_arch = "aarch64"))]

use noko_adapter::{
    workflow_plugin::{BuiltinWorkflow, WorkflowBinding, WorkflowPluginAdapter},
    x_workflow::XWorkflowCommand,
};
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::{PluginAdmission, PluginLifecycle},
    manifest::Platform,
    registry::PluginStore,
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    PluginExecutor, PluginResolver,
};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::json;
use std::{collections::BTreeMap, fs, os::unix::net::UnixListener, path::PathBuf, time::Duration};
use tokio_util::sync::CancellationToken;

struct NoBuiltins;
impl BuiltinWorkflow for NoBuiltins {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected builtin".into())) })
    }
}

struct Scratch(PathBuf);
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[tokio::test]
async fn real_x_digest_reader_through_workflow_adapter() {
    let Some(bin_dir) = std::env::var_os("NOKO_X_WORKFLOW_SMOKE_BIN_DIR") else {
        return;
    };
    let bin_dir = PathBuf::from(bin_dir);
    assert!(
        bin_dir.is_absolute(),
        "smoke binary directory must be absolute"
    );
    let bin_dir = bin_dir.canonicalize().unwrap();
    let base = PathBuf::from(format!("/tmp/noko-x-smoke-{}", std::process::id()));
    fs::create_dir(&base).unwrap();
    let scratch = Scratch(base.canonicalize().unwrap());
    let app = scratch.0.join("app");
    let owner = scratch.0.join("owner");
    fs::create_dir_all(app.join("plugin")).unwrap();
    fs::create_dir(&owner).unwrap();
    let _socket = UnixListener::bind(app.join("plugin/plugin-api.sock")).unwrap();
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../plugins/x")
        .canonicalize()
        .unwrap();
    let store = PluginStore::create(&scratch.0.join("private")).unwrap();
    let admission = PluginAdmission::new(
        Platform::DarwinArm64,
        "0.1.0".parse().unwrap(),
        Some(&bin_dir),
    )
    .unwrap();
    let record = PluginLifecycle::new(&store, &admission)
        .link(&root, "2025-01-02T03:04:05Z".parse().unwrap())
        .expect("canonical X manifest must link with real reader and writer");
    let target = AuthorizedPluginTarget::ManifestAction {
        package_id: "x".into(),
        action_name: "digest".into(),
        version: "0.1.0".into(),
        integrity_digest: record.manifest_digest().to_string(),
    };
    let registry = PluginInvocationRegistry::new();
    let host = PluginLaunchHost {
        app_root: app,
        owner_home: owner,
        worker_executable: PathBuf::from("/usr/bin/true"),
        api_url: None,
        build_runtime_parent: None,
        build_tools: BTreeMap::new(),
    };
    let bindings = [WorkflowBinding {
        workflow: "noko/x-digest".into(),
        package: "x".into(),
        action: "digest".into(),
    }];
    let stores = [&store];
    let adapter = WorkflowPluginAdapter {
        stores: &stores,
        admission: &admission,
        registry: &registry,
        host: &host,
        bindings: &bindings,
        commands: &XWorkflowCommand,
        builtins: &NoBuiltins,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(10),
    };
    adapter.resolve(&target).unwrap();
    let mut wrong = target.clone();
    if let AuthorizedPluginTarget::ManifestAction {
        integrity_digest, ..
    } = &mut wrong
    {
        *integrity_digest = "0".repeat(64);
    }
    assert!(adapter.resolve(&wrong).is_err());
    let config = json!({"operation":"no-digest-output"});
    let request = PluginExecutionRequest {
        operation_id: "synthetic".into(),
        input: json!({"stepId":"synthetic", "upstream":[]}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let result = adapter
        .execute_authored(
            &target,
            &request,
            PluginAuthoredContext {
                version: Some("1"),
                config: config.as_object(),
            },
        )
        .await
        .expect("real X digest reader must succeed through the confined launcher");
    assert_eq!(result.output["status"], "no_digest");
}
