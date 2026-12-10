use super::*;
use noko_plugin::{
    lifecycle::PluginLifecycle,
    resolution::{PluginResolver as ManifestResolver, ResolvedWorkflowAction},
};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use std::os::unix::{fs::PermissionsExt, net::UnixListener};

#[tokio::test]
async fn official_web_collect_uses_catalog_authority_and_authenticated_action() {
    let (temp, mut host, _, _) = fixture();
    // Allow startup under parallel load while keeping a bounded liveness check.
    host.ports.timeout = Duration::from_secs(30);
    let root = temp.path().canonicalize().unwrap();
    #[cfg(target_os = "macos")]
    let socket_root = tempfile::Builder::new()
        .prefix("nk-IMPL11-")
        .tempdir_in("/private/tmp")
        .unwrap();
    #[cfg(not(target_os = "macos"))]
    let socket_root = tempfile::tempdir().unwrap();
    let app = socket_root.path().join("app");
    let bins = root.join("bin");
    std::fs::create_dir_all(app.join("plugin")).unwrap();
    std::fs::create_dir(&bins).unwrap();
    let _socket = UnixListener::bind(app.join("plugin/plugin-api.sock")).unwrap();
    let exe = bins.join("noko-web");
    std::fs::write(&exe, r##"#!/bin/sh
[ "$#" -eq 1 ] && [ "$1" = collect ] || exit 2
input=$(cat)
[ "$input" = '{"action":"compact-state","context":{"fixture":true},"options":{"kind":"index"}}' ] || exit 3
printf '%s' '{"kind":"web-collection-state","state":{},"context":{"fixture":true}}'
"##).unwrap();
    std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o700)).unwrap();
    let plugin_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../plugins/web")
        .canonicalize()
        .unwrap();
    let store = Arc::new(PluginStore::create(&root.join("plugin-store")).unwrap());
    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "0.1.0".parse().unwrap(), Some(&bins)).unwrap();
    let record = PluginLifecycle::new(&store, &admission)
        .link(&plugin_root, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap();
    let selected = official_web_collect_action(&[&store], &admission).unwrap();
    assert_eq!(
        selected.integrity_digest,
        record.manifest_digest().to_string()
    );
    let ResolvedWorkflowAction::External(resolved) = ManifestResolver::new(&[&store], &admission)
        .resolve_manifest_action("noko/web-collect")
        .unwrap()
    else {
        panic!("expected manifest action")
    };
    assert_eq!(selected.entrypoint, resolved.pinned_executable());
    assert_eq!(selected.manifest_root, plugin_root);
    host.ports.stores = vec![store];
    let admission_bins = bins.clone();
    host.ports.admission = Arc::new(move || {
        Ok(PluginAdmission::new(
            Platform::DarwinArm64,
            "0.1.0".parse().unwrap(),
            Some(&admission_bins),
        )
        .unwrap())
    });
    let launch_app = app.clone();
    let launch_root = root.clone();
    host.ports.launch = Arc::new(move || PluginLaunchHost {
        app_root: launch_app.clone(),
        owner_home: launch_root.clone(),
        worker_executable: PathBuf::from("/usr/bin/true"),
        api_url: None,
        build_runtime_parent: None,
        build_tools: BTreeMap::new(),
    });
    host.ports.bindings = Arc::new(|| {
        vec![noko_adapter::workflow_plugin::WorkflowBinding {
            workflow: "noko/web-collect".into(),
            package: "web".into(),
            action: "collect".into(),
        }]
    });
    let workflow_dir = root.join("workflows/flow");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    std::fs::write(workflow_dir.join("workflow.json"), serde_json::to_vec(&json!({
        "id":"flow", "nodes":[{"id":"web", "kind":"plugin", "pluginId":"noko/web-collect", "config":{"action":"compact-state", "options":{"kind":"index"}, "context":{"fixture":true}}}],
        "steps":[{"id":"s", "nodeId":"web"}]
    })).unwrap()).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.clone()),
    ));
    let origin = catalog
        .resolve(&WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    host.ports.grants.clear();
    host.ports.grants.insert(
        (origin.clone(), WorkflowId::new("flow").unwrap()),
        WorkflowGrants::default(),
    );
    let mut inline = InlineCatalogFactory {
        catalog,
        selectors: [(
            "flow".into(),
            ("altered-origin".into(), WorkflowId::new("flow").unwrap()),
        )]
        .into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: [PluginId::new("noko/web-collect").unwrap()].into(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: host.ports.clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: None,
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: [(
                (
                    origin.clone(),
                    WorkflowId::new("flow").unwrap(),
                    NodeId::new("web").unwrap(),
                ),
                json!({}),
            )]
            .into(),
        },
    };
    assert!(inline.resolve("flow", None).is_err());
    inline.selectors.get_mut("flow").unwrap().0 = origin.clone();
    let inline = Arc::new(inline);
    let (_other_temp, mut other_host, _, _) = fixture();
    other_host.ports.grants.clear();
    other_host.ports.grants.insert(
        (origin.clone(), WorkflowId::new("flow").unwrap()),
        WorkflowGrants::default(),
    );
    other_host.ports.grants.insert(
        ("competing".into(), WorkflowId::new("flow").unwrap()),
        WorkflowGrants::default(),
    );
    assert!(catalog_execution_factory(inline.clone(), Arc::new(Ports), other_host.ports).is_err());
    let composed = catalog_execution_factory(inline, Arc::new(Ports), host.ports).unwrap();
    let trusted = composed.resolve("flow", None).unwrap();
    assert_eq!(trusted.actions, vec![selected.clone()]);
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .unwrap();
    assert_eq!(
        workflow.steps[0].plugin_target,
        Some(AuthorizedPluginTarget::ManifestAction {
            package_id: "web".into(),
            action_name: "collect".into(),
            version: selected.version.clone(),
            integrity_digest: selected.integrity_digest.clone(),
        })
    );
    let driver = composed.driver(&workflow, &trusted.payloads).unwrap();
    let mut altered = workflow.steps[0].plugin_target.clone().unwrap();
    if let AuthorizedPluginTarget::ManifestAction {
        integrity_digest, ..
    } = &mut altered
    {
        *integrity_digest = "0".repeat(64);
    }
    assert!(
        driver
            .plugin_resolver
            .as_ref()
            .unwrap()
            .resolve(&altered)
            .is_err()
    );
    let now = chrono::Utc::now();
    let sid = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: sid.clone(),
        root_session_id: sid,
        parent_session_id: None,
        workflow_id: WorkflowId::new("flow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let outcome = driver
        .execute_and_validate(
            &workflow.steps[0],
            &snapshot,
            &ExecutionId::new("attempt").unwrap(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(
        outcome.accepted_output,
        json!({"kind":"web-collection-state","state":{},"context":{"fixture":true}})
    );
}
