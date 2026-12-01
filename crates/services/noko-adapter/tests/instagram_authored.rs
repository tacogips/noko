#![cfg(target_os = "macos")]

use std::{
    collections::BTreeMap,
    fs,
    os::unix::{fs::PermissionsExt, net::UnixListener},
    path::PathBuf,
    time::Duration,
};

use noko_adapter::instagram_workflow::{InstagramReadRouter, InstagramWorkflowCommand};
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
async fn registered_instagram_read_dispatches_authored_filtered_synthetic_request() {
    let base = PathBuf::from(format!("/tmp/noko-ig-authored-{}", std::process::id()));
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
[ "$#" -eq 8 ] || exit 2
[ "$1" = media ] && [ "$2" = list ] && [ "$3" = --account-id ] && [ "$4" = fixture-account ] && [ "$5" = --after ] && [ "$6" = fixture_A=- ] && [ "$7" = --limit ] && [ "$8" = 2 ] || exit 3
printf '%s' '{"ok":true,"data":[{"id":"fixture-media-001","caption":"Invented test image"}],"paging":{"cursors":{"after":"fixture_next"}}}'
"##;
    for name in ["noko-instagram-reader", "noko-instagram-writer"] {
        let path = bins.join(name);
        fs::write(&path, script).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../plugins/instagram")
        .canonicalize()
        .unwrap();
    let store = PluginStore::create(&scratch.0.join("private")).unwrap();
    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "0.1.0".parse().unwrap(), Some(&bins)).unwrap();
    let record = PluginLifecycle::new(&store, &admission)
        .link(&root, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let target = AuthorizedPluginTarget::ManifestAction {
        package_id: "instagram".into(),
        action_name: "read".into(),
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
        workflow: "noko/instagram-read".into(),
        package: "instagram".into(),
        action: "read".into(),
    }];
    let stores = [&store];
    let adapter = WorkflowPluginAdapter {
        stores: &stores,
        admission: &admission,
        registry: &registry,
        host: &host,
        bindings: &bindings,
        commands: &InstagramReadRouter(std::sync::Arc::new(InstagramWorkflowCommand)),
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
    let config = json!({"operation":"media.list"});
    let request = PluginExecutionRequest {
        operation_id: "synthetic".into(),
        input: json!({"account-id":"fixture-account", "limit":"2", "after":"fixture_A=-", "access_token":"must-not-appear", "unrelated":"must-not-appear"}),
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
        json!({"data":[{"id":"fixture-media-001","caption":"Invented test image"}],"paging":{"cursors":{"after":"fixture_next"}}})
    );
}
