#![cfg(target_os = "macos")]

use std::{
    collections::BTreeMap,
    fs,
    os::unix::{fs::PermissionsExt, net::UnixListener},
    path::PathBuf,
    time::Duration,
};

use noko_adapter::web_workflow::{WebCollectCommand, WebCollectRouter};
use noko_adapter::workflow_plugin::{BuiltinWorkflow, WorkflowBinding, WorkflowPluginAdapter};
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
async fn registered_web_collect_dispatches_authored_synthetic_request() {
    let base = PathBuf::from(format!("/tmp/noko-web-authored-{}", std::process::id()));
    fs::create_dir(&base).unwrap();
    let scratch = Scratch(base.canonicalize().unwrap());
    let app = scratch.0.join("app");
    let owner = scratch.0.join("owner");
    let bins = scratch.0.join("bin");
    fs::create_dir_all(app.join("plugin")).unwrap();
    fs::create_dir(&owner).unwrap();
    fs::create_dir(&bins).unwrap();
    let _socket = UnixListener::bind(app.join("plugin/plugin-api.sock")).unwrap();
    // Equivalent mock provider: accept exactly the read planner's expected target.
    // Any extra runtime option, route, or request field causes the process to fail.
    let script = r##"#!/bin/sh
[ "$#" -eq 1 ] && [ "$1" = collect ] || exit 2
input=$(cat)
[ "$input" = '{"action":"collect","context":{"fixture":true},"options":{"kind":"feed","url":"https://example.invalid/feed"}}' ] || exit 3
printf '%s' '{"kind":"web-collection","records":[],"state":{},"context":{"fixture":true}}'
"##;
    let path = bins.join("noko-web");
    fs::write(&path, script).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../plugins/web")
        .canonicalize()
        .unwrap();
    let store = PluginStore::create(&scratch.0.join("private")).unwrap();
    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "0.1.0".parse().unwrap(), Some(&bins)).unwrap();
    let record = PluginLifecycle::new(&store, &admission)
        .link(&root, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let target = AuthorizedPluginTarget::ManifestAction {
        package_id: "web".into(),
        action_name: "collect".into(),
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
        workflow: "noko/web-collect".into(),
        package: "web".into(),
        action: "collect".into(),
    }];
    let stores = [&store];
    let adapter = WorkflowPluginAdapter {
        stores: &stores,
        admission: &admission,
        registry: &registry,
        host: &host,
        bindings: &bindings,
        commands: &WebCollectRouter(std::sync::Arc::new(WebCollectCommand)),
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
    let config = json!({"action":"collect", "options":{"kind":"feed", "url":"https://example.invalid/feed"}, "context":{"fixture":true}});
    let request = PluginExecutionRequest {
        operation_id: "synthetic".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let authored = PluginAuthoredContext {
        version: Some("1"),
        config: config.as_object(),
    };
    assert!(
        adapter
            .execute_authored(&wrong, &request, authored)
            .await
            .is_err()
    );
    let result = adapter
        .execute_authored(&target, &request, authored)
        .await
        .unwrap();
    assert_eq!(
        result.output,
        json!({"kind":"web-collection", "records":[], "state":{}, "context":{"fixture":true}})
    );
}
