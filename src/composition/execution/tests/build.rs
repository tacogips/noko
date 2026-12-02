use super::{count, input};
use crate::composition::{
    Composition,
    execution::{
        build::{BuildError, LocalExecutionConfig, build},
        container::ContainerPrecheckError,
        provider::LocalExecution,
        resolve::WorkflowRef,
    },
    session_store::LocalSessionStore,
};
use noko_graphql::execution::LaunchControls;
use noko_registry::catalog::WorkflowScope;
use noko_session::{SessionId, SessionStatus};
use serde_json::json;
use std::{path::Path, sync::Arc};

struct Harness {
    _temp: tempfile::TempDir,
    ctx: Composition,
    store: LocalSessionStore,
}
impl Harness {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let home = root.join("home");
        let cwd = root.join("work");
        let app_root = root.join("app");
        for path in [&home, &cwd, &app_root] {
            std::fs::create_dir(path).unwrap();
        }
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let ctx = Composition {
            env: Default::default(),
            home,
            cwd,
            app_root,
            executable: root.join("noko"),
        };
        let store = LocalSessionStore::open(Some(&root.join("sessions")), &ctx).unwrap();
        Self {
            _temp: temp,
            ctx,
            store,
        }
    }
    async fn build(
        self,
        fixture: &str,
        scenario: Option<&str>,
    ) -> (
        Result<LocalExecution, BuildError>,
        Arc<noko_store_sqlite::SqliteStore>,
        tempfile::TempDir,
    ) {
        let base = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/run")
            .join(fixture);
        self.build_path(&base, scenario).await
    }
    async fn build_path(
        self,
        base: &Path,
        scenario: Option<&str>,
    ) -> (
        Result<LocalExecution, BuildError>,
        Arc<noko_store_sqlite::SqliteStore>,
        tempfile::TempDir,
    ) {
        let database = self.store.store.clone();
        let result = build(
            &self.ctx,
            LocalExecutionConfig {
                working_dir: self.ctx.cwd.clone(),
                store: self.store,
                artifact_root: self.ctx.app_root.join("artifacts"),
                scenario: scenario.map(|name| base.join(name)),
                workflow_ref: WorkflowRef::Path(base.to_owned()),
                scope: WorkflowScope::Auto,
            },
        )
        .await;
        (result, database, self._temp)
    }
}
fn named_input(name: &str) -> noko_graphql::execution::ExecuteWorkflowInput {
    let mut input = input();
    input.workflow_name = name.into();
    input
}
fn count_for(store: &noko_store_sqlite::SqliteStore, sql: &str, value: &str) -> i64 {
    store
        .transaction(|tx| {
            tx.connection()
                .query_row(sql, [value], |row| row.get(0))
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .unwrap()
}
#[tokio::test]
async fn build_simple_with_scenario_is_generation_claimed() {
    let (execution, store, _temp) = Harness::new().build("simple", Some("scenario.json")).await;
    let execution = execution.unwrap();
    let launched = execution
        .launch(named_input("simple"), LaunchControls::default())
        .await
        .unwrap();
    assert_eq!(launched.status, "completed");
    assert_eq!(
        count_for(
            &store,
            "SELECT COUNT(*) FROM workflow_runtime_snapshots WHERE session_id = ?1",
            &launched.session_id
        ),
        1
    );
    let snapshot = execution
        .snapshot(&SessionId::new(launched.session_id.as_str()).unwrap())
        .unwrap()
        .unwrap();
    assert_eq!(
        snapshot
            .executions
            .iter()
            .find(|step| step.step_id.as_str() == "two")
            .unwrap()
            .accepted_output,
        Some(json!({"value": 2}))
    );
    assert!(
        count_for(
            &store,
            "SELECT COUNT(*) FROM workflow_session_claims WHERE session_id = ?1",
            &launched.session_id
        ) > 0
    );
    assert!(count(&store, "workflow_attempt_proofs") > 0);
}
#[tokio::test]
async fn build_slow_scenario_cancel_persists_cancelled() {
    let (execution, _, _temp) = Harness::new().build("slow", Some("scenario.json")).await;
    let execution = Arc::new(execution.unwrap());
    let cancel = tokio_util::sync::CancellationToken::new();
    let (tx, rx) = tokio::sync::oneshot::channel();
    let run = {
        let execution = execution.clone();
        let cancel = cancel.clone();
        tokio::spawn(async move {
            execution
                .launch(
                    named_input("slow"),
                    LaunchControls {
                        cancel: Some(cancel),
                        session_started: Some(tx),
                    },
                )
                .await
        })
    };
    let id = rx.await.unwrap();
    cancel.cancel();
    assert_eq!(run.await.unwrap().unwrap().status, "cancelled");
    assert_eq!(
        execution
            .snapshot(&SessionId::new(id).unwrap())
            .unwrap()
            .unwrap()
            .status,
        SessionStatus::Cancelled
    );
}
#[tokio::test]
async fn build_rejects_scenario_not_covering_agents() {
    let (result, store, _temp) = Harness::new()
        .build("simple", Some("scenario_missing.json"))
        .await;
    assert!(matches!(result, Err(BuildError::Usage(_))));
    assert_eq!(count(&store, "workflow_runtime_snapshots"), 0);
}
#[tokio::test]
async fn build_rejects_templated_agent_prompt_before_session() {
    let harness = Harness::new();
    let fixture = harness.ctx.cwd.join("agent_template");
    std::fs::create_dir(&fixture).unwrap();
    std::fs::write(
        fixture.join("workflow.json"),
        r#"{"id":"agent_template","nodes":[{"id":"agent","kind":"agent","executionBackend":"codex-agent","promptTemplate":"Hello {{name}}"}]}"#,
    )
    .unwrap();
    let (result, store, _temp) = harness.build_path(&fixture, None).await;
    assert!(
        matches!(result, Err(BuildError::Rejected(ref err)) if err.code == "INVALID_EXECUTION" && err.message.contains("agent prompt templates require rendering"))
    );
    assert_eq!(count(&store, "workflow_runtime_snapshots"), 0);
}
#[tokio::test]
async fn build_agent_literal_constructs_routes_without_running() {
    let (result, store, _temp) = Harness::new().build("agent_literal", None).await;
    assert!(result.is_ok());
    assert_eq!(count(&store, "workflow_runtime_snapshots"), 0);
}
#[tokio::test]
async fn build_rejects_unsupported_fanout_before_session() {
    let (result, store, _temp) = Harness::new().build("fanout_write_ownership", None).await;
    assert!(
        matches!(result, Err(BuildError::Rejected(ref err)) if err.message == "Local publication is not supported")
    );
    assert_eq!(count(&store, "workflow_runtime_snapshots"), 0);
}
#[tokio::test]
async fn build_container_node_precheck_fails_closed() {
    let (result, store, _temp) = Harness::new().build("container_node", None).await;
    assert!(matches!(
        result,
        Err(BuildError::Container(ContainerPrecheckError::Unavailable(
            noko_sandbox::WorkflowContainerError::Selection(
                noko_sandbox::ContainerError::DefaultUnavailable
            )
        )))
    ));
    assert_eq!(count(&store, "workflow_runtime_snapshots"), 0);
}
#[tokio::test]
async fn receipt_rows_written_for_observed_events() {
    let (result, store, _temp) = Harness::new()
        .build("simple", Some("scenario_event.json"))
        .await;
    let execution = result.unwrap();
    let launched = execution
        .launch(named_input("simple"), LaunchControls::default())
        .await
        .unwrap();
    assert_eq!(launched.status, "completed");
    let snapshot = execution
        .snapshot(&SessionId::new(launched.session_id.as_str()).unwrap())
        .unwrap()
        .unwrap();
    let step = snapshot
        .executions
        .iter()
        .find(|step| step.step_id.as_str() == "one")
        .unwrap();
    let count = store.transaction(|tx| tx.connection().query_row(
        "SELECT COUNT(*) FROM workflow_backend_event_receipts WHERE session_id = ?1 AND execution_id = ?2",
        [launched.session_id.as_str(), step.execution_id.as_str()], |row| row.get::<_, i64>(0)
    ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))).unwrap();
    assert_eq!(count, 1);
}

#[test]
fn container_precheck_detects_apple() {
    use crate::composition::execution::container::precheck;
    use noko_sandbox::{ContainerInventory, ContainerRegistry, ContainerRuntime, EnvMap};

    let registry = ContainerRegistry::parse_toml(
        "default = 'apple'\n[profiles.apple]\nruntime = 'apple-container'\nimage = 'synthetic:local'\n",
    )
    .unwrap();
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::AppleContainer,
            "/noko-apple-container".into(),
            ["synthetic:local".into()],
        )
        .unwrap();
    for node in [
        json!({"id":"n", "kind":"agent", "sandbox":{"backend":"container"}}),
        json!({"id":"n", "kind":"agent", "sandbox":{"backend":"container", "container":{"runtime":"apple-container", "image":"synthetic:local"}}}),
        json!({"id":"n", "kind":"agent", "sandbox":{"backend":"container", "container":{"profile":"apple"}}}),
        json!({"id":"n", "kind":"container", "container":{"command":["/bin/cat"], "runtime":"apple-container", "image":"synthetic:local"}}),
    ] {
        let workflow = noko_workflow::model::WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"w", "nodes":[node]})).unwrap(),
        )
        .unwrap();
        assert!(
            precheck(&workflow, &registry, &inventory, &EnvMap::new())
                .unwrap()
                .apple
        );
    }
    let plain = noko_workflow::model::WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"w", "nodes":[{"id":"n", "kind":"agent"}]})).unwrap(),
    )
    .unwrap();
    assert!(
        !precheck(&plain, &registry, &inventory, &EnvMap::new())
            .unwrap()
            .apple
    );
}

#[cfg(unix)]
async fn build_with_damaged_plugin(reference: &str) -> Result<LocalExecution, BuildError> {
    use crate::composition::execution::{
        build::build_with_overrides,
        host::plugin_admission,
        host_overrides::{HostOverrides, ServePlugins},
    };
    use noko_plugin::{lifecycle::PluginLifecycle, registry::PluginStore};
    use std::os::unix::fs::PermissionsExt;

    let harness = Harness::new();
    let registry_path = harness.ctx.cwd.join(".noko/plugins");
    std::fs::create_dir_all(registry_path.parent().unwrap()).unwrap();
    let store = PluginStore::create(&registry_path).unwrap();
    let admission = plugin_admission().unwrap();
    for (id, action) in [("healthy", "healthy-run"), ("broken", "broken-run")] {
        let source = harness.ctx.cwd.join(id);
        std::fs::create_dir_all(source.join("bin")).unwrap();
        let manifest = format!(
            "id = '{id}'\nname = '{id}'\nversion = '1.0.0'\n[[actions]]\nname = '{action}'\nexecutable = 'bin/run'\nworkflow_ids = ['noko/{id}-action']\n"
        );
        std::fs::write(source.join("noko-plugin.toml"), manifest).unwrap();
        let executable = source.join("bin/run");
        std::fs::write(&executable, "#!/bin/sh\nprintf '{}\\n'\n").unwrap();
        std::fs::set_permissions(executable, std::fs::Permissions::from_mode(0o700)).unwrap();
        PluginLifecycle::new(&store, &admission)
            .link(&source, chrono::Utc::now())
            .unwrap();
    }
    std::fs::write(harness.ctx.cwd.join("broken/noko-plugin.toml"), "corrupt").unwrap();
    if reference == "noko/healthy-action" {
        let healthy = noko_plugin::manifest::PluginId::parse("healthy").unwrap();
        assert!(
            PluginLifecycle::new(&store, &admission)
                .admit_enabled(&healthy)
                .is_ok()
        );
        let stores = [&store];
        let resolver = noko_plugin::resolution::PluginResolver::new(&stores, &admission);
        assert!(matches!(
            resolver.resolve(reference),
            Err(noko_plugin::resolution::PluginResolutionError::RegistrationUnavailable)
        ));
    }
    let fixture = harness.ctx.cwd.join("workflow");
    std::fs::create_dir(&fixture).unwrap();
    std::fs::write(
        fixture.join("workflow.json"),
        json!({"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":reference,"config":{"items":[1,2,3],"size":2}}],"steps":[{"id":"run","nodeId":"run"}]}).to_string(),
    ).unwrap();
    let overrides = HostOverrides {
        serve_plugins: Some(ServePlugins {
            registry: noko_plugin::invocation::PluginInvocationRegistry::new(),
            api_url: None,
        }),
        ..Default::default()
    };
    build_with_overrides(
        &harness.ctx,
        LocalExecutionConfig {
            working_dir: harness.ctx.cwd.clone(),
            store: harness.store,
            artifact_root: harness.ctx.app_root.join("artifacts"),
            scenario: None,
            workflow_ref: WorkflowRef::Path(fixture),
            scope: WorkflowScope::Auto,
        },
        &overrides,
    )
    .await
    .map(|(mut execution, _, _)| {
        execution.temporary = Some(harness._temp);
        execution
    })
}

#[cfg(unix)]
#[tokio::test]
async fn unrelated_unavailable_plugin_does_not_prevent_build() {
    assert!(
        build_with_damaged_plugin("healthy/healthy-run")
            .await
            .is_ok()
    );
}

#[cfg(unix)]
#[tokio::test]
async fn canonical_custom_id_builds_with_unrelated_unreadable_registration() {
    assert!(
        build_with_damaged_plugin("noko/healthy-action")
            .await
            .is_ok()
    );
}

#[cfg(unix)]
#[tokio::test]
async fn selected_unavailable_plugin_is_rejected() {
    for reference in ["broken/broken-run", "broken-run"] {
        let result = build_with_damaged_plugin(reference).await;
        assert!(
            matches!(result, Err(BuildError::Rejected(ref err)) if err.message == "Selected plugin could not be admitted"),
            "reference: {reference}"
        );
    }
}

#[cfg(unix)]
async fn build_with_official_claim(
    id: &str,
    action: &str,
    executable: &str,
    reference: &str,
    damage_other: bool,
    damaged_id: &str,
) -> Result<LocalExecution, BuildError> {
    use crate::composition::execution::{
        build::build_with_overrides,
        host::plugin_admission,
        host_overrides::{HostOverrides, ServePlugins},
    };
    use noko_plugin::{lifecycle::PluginLifecycle, registry::PluginStore};
    use std::os::unix::fs::PermissionsExt;

    let harness = Harness::new();
    let registry_path = harness.ctx.cwd.join(".noko/plugins");
    std::fs::create_dir_all(registry_path.parent().unwrap()).unwrap();
    let store = PluginStore::create(&registry_path).unwrap();
    let admission = plugin_admission().unwrap();
    for (plugin, plugin_action, binary, workflow) in [
        (id, action, executable, "noko/gmail-read"),
        (damaged_id, "run", "unrelated-bin", "noko/unrelated-action"),
    ] {
        let source = harness.ctx.cwd.join(plugin);
        std::fs::create_dir_all(source.join("bin")).unwrap();
        std::fs::write(source.join("noko-plugin.toml"), format!("id = '{plugin}'\nname = '{plugin}'\nversion = '1.0.0'\n[[actions]]\nname = '{plugin_action}'\nexecutable = 'bin/{binary}'\nworkflow_ids = ['{workflow}']\n")).unwrap();
        let path = source.join("bin").join(binary);
        std::fs::write(&path, "#!/bin/sh\nprintf '{}\\n'\n").unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
        PluginLifecycle::new(&store, &admission)
            .link(&source, chrono::Utc::now())
            .unwrap();
    }
    if damage_other {
        std::fs::write(
            harness.ctx.cwd.join(damaged_id).join("noko-plugin.toml"),
            "corrupt",
        )
        .unwrap();
    }
    let fixture = harness.ctx.cwd.join("workflow");
    std::fs::create_dir(&fixture).unwrap();
    std::fs::write(fixture.join("workflow.json"), json!({"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":reference,"config":{}}],"steps":[{"id":"run","nodeId":"run"}]}).to_string()).unwrap();
    let overrides = HostOverrides {
        serve_plugins: Some(ServePlugins {
            registry: noko_plugin::invocation::PluginInvocationRegistry::new(),
            api_url: None,
        }),
        ..Default::default()
    };
    build_with_overrides(
        &harness.ctx,
        LocalExecutionConfig {
            working_dir: harness.ctx.cwd.clone(),
            store: harness.store,
            artifact_root: harness.ctx.app_root.join("artifacts"),
            scenario: None,
            workflow_ref: WorkflowRef::Path(fixture),
            scope: WorkflowScope::Auto,
        },
        &overrides,
    )
    .await
    .map(|(execution, _, _)| execution)
}

#[cfg(unix)]
#[tokio::test]
async fn official_binding_is_required_for_alias_candidates() {
    let manifest = noko_plugin::manifest::PluginManifest::parse(
        "id = 'gmail'\nname = 'Gmail'\nversion = '1.0.0'\n[[actions]]\nname = 'read'\nexecutable = 'noko-gmail-reader'\nworkflow_ids = ['noko/gmail-read']\n",
    ).unwrap();
    assert!(
        noko_plugin::resolution::require_official_binding(
            "noko/gmail-read",
            manifest.id(),
            &manifest.actions()[0],
        )
        .is_ok()
    );
    let result = build_with_official_claim(
        "impostor",
        "read",
        "noko-gmail-reader",
        "impostor/read",
        true,
        "unrelated",
    )
    .await;
    assert!(
        matches!(result, Err(BuildError::Rejected(ref err)) if err.message == "Official plugin binding mismatch")
    );
}

#[cfg(unix)]
#[tokio::test]
async fn official_binding_is_required_for_canonical_candidates_with_unreadable_registration() {
    let result = build_with_official_claim(
        "impostor",
        "read",
        "noko-gmail-reader",
        "noko/gmail-read",
        true,
        "unrelated",
    )
    .await;
    assert!(
        matches!(result, Err(BuildError::Rejected(ref err)) if err.message == "Official plugin binding mismatch")
    );
}

#[cfg(unix)]
#[tokio::test]
async fn canonical_official_id_rejects_unreadable_official_registration() {
    let result = build_with_official_claim(
        "impostor",
        "read",
        "noko-gmail-reader",
        "noko/gmail-read",
        true,
        "gmail",
    )
    .await;
    assert!(
        matches!(result, Err(BuildError::Rejected(ref err)) if err.message == "Selected plugin could not be admitted")
    );
}

#[cfg(unix)]
#[tokio::test]
async fn canonical_builtin_ignores_unrelated_unreadable_registration() {
    let execution = build_with_damaged_plugin("noko/array-batch").await.unwrap();
    let result = execution
        .launch(named_input("workflow"), LaunchControls::default())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
}

#[cfg(unix)]
#[tokio::test]
#[ignore = "canonical binding and runtime resolution require fixes in noko-workflow and noko-plugin"]
async fn canonical_custom_id_ignores_unrelated_unreadable_registration() {
    let execution = build_with_damaged_plugin("noko/healthy-action")
        .await
        .unwrap();
    let result = execution
        .launch(named_input("workflow"), LaunchControls::default())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
}

#[cfg(unix)]
#[tokio::test]
#[ignore = "runtime resolution currently rejects unrelated unreadable registrations"]
async fn alias_action_ignores_unrelated_unreadable_registration_at_runtime() {
    let execution = build_with_damaged_plugin("healthy/healthy-run")
        .await
        .unwrap();
    let result = execution
        .launch(named_input("workflow"), LaunchControls::default())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
}
