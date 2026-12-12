//! A staged CLI attachment survives host admission and recovery validation.
use super::*;
use crate::composition::execution::{
    build::{LocalExecutionConfig, build_with_overrides},
    host_overrides::HostOverrides,
    resolve::{self, WorkflowRef},
};
use noko_graphql::execution::ResumeSessionInput;
use noko_registry::catalog::WorkflowScope;
use noko_session::{
    NodeOutcome, PluginExecutionRequest, PluginExecutor, SessionId, SessionStatus, SessionStore,
};
use noko_workflow::plugin::AuthorizedPluginTarget;
use std::sync::Mutex;

struct Spy(Mutex<Vec<Value>>);
impl PluginExecutor for Spy {
    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            self.0
                .lock()
                .unwrap()
                .extend(request.attachments.iter().map(|a| a.value.clone()));
            Ok(NodeOutcome {
                output: json!({"audioSegments":{"status":"completed","durationSeconds":1.0,"segments":[]}}),
            })
        })
    }
}
struct FactoryWithSpy {
    inner: Arc<dyn ExecutionFactory>,
    spy: Arc<Spy>,
    expected: Value,
}
impl ExecutionFactory for FactoryWithSpy {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        self.inner.resolve(name, instance)
    }
    fn artifact_binding(
        &self,
        workflow: &TrustedWorkflow,
    ) -> Result<Option<Value>, ExecutionRejection> {
        self.inner.artifact_binding(workflow)
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let mut driver = self.inner.driver(workflow, payloads)?;
        let DispatchNode::Plugin { attachments, .. } =
            &driver.nodes[&NodeId::new("audio").unwrap()]
        else {
            panic!("media node is not dispatched as a plugin")
        };
        assert_eq!(attachments.len(), 1);
        assert_eq!(attachments[0].value["sha256"], self.expected["sha256"]);
        assert_eq!(attachments[0].value["filePath"], self.expected["filePath"]);
        driver.plugin_executor = Some(self.spy.clone());
        Ok(driver)
    }
}
#[tokio::test]
async fn staged_media_attachment_is_dispatched_and_revalidated_on_recovery() {
    use noko_ai_agents::utilities::synthesis::Provider;
    use noko_server::builtin_execution::{MediaGrant, MediaProviderGrant};
    use std::time::Duration;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    for name in ["home", "app", "work", "workflow"] {
        std::fs::create_dir(root.join(name)).unwrap();
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(root.join("app"), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::fs::write(root.join("workflow/workflow.json"), br#"{"id":"fixture","nodes":[{"id":"audio","kind":"plugin","pluginId":"noko/audio-segments","version":"1","config":{"segmentSeconds":30}}],"steps":[{"id":"run","nodeId":"audio"}]}"#).unwrap();
    std::fs::write(
        root.join("work/input.wav"),
        b"RIFF....WAVEsynthetic waveform",
    )
    .unwrap();
    let artifacts = root.join("app/artifacts");
    let bindings = crate::commands::run::attachments::stage(
        &["audio=input.wav:source".into()],
        &root.join("work"),
        &artifacts,
    )
    .unwrap();
    let reference = bindings[&NodeId::new("audio").unwrap()][0].clone();
    let env = resolve::test_support::isolated_config_env(&root, "");
    let ctx = Composition::from_parts(
        Default::default(),
        env,
        root.join("home"),
        root.join("work"),
        root.join("app"),
        root.join("noko"),
    );
    let store = LocalSessionStore::open(&ctx).unwrap();
    let wf_id = resolve::test_support::register_bundle(&store, &root.join("workflow"));
    let (resolved, _stage) =
        resolve::stage_db_catalog(&ctx, &store, &wf_id, WorkflowScope::Auto, false).unwrap();
    let grant = MediaGrant {
        output_root: artifacts.join("media").canonicalize().unwrap(),
        max_input_bytes: 25_000_000,
        artifacts: Default::default(),
        providers: [(
            Provider::Voicevox,
            MediaProviderGrant {
                base_url: "http://127.0.0.1:1".into(),
                credential: None,
                default_model: None,
                models: Default::default(),
            },
        )]
        .into(),
        apple: None,
        command: None,
        tools: None,
        default_provider: None,
        timeout: Duration::from_secs(5),
    };
    let (built, name, _) = build_with_overrides(
        &ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: ctx.cwd.clone(),
            store: LocalSessionStore {
                store: store.store.clone(),
                locks: store.locks.clone(),
                database_path: store.database_path.clone(),
            },
            artifact_root: artifacts,
            scenario: None,
            workflow_ref: WorkflowRef::Registered(wf_id),
            scope: WorkflowScope::Auto,
        },
        &HostOverrides {
            media_test_grant: Some(grant),
            media_artifact_workflow: Some((resolved.origin, resolved.id)),
            media_artifacts: bindings,
            ..Default::default()
        },
    )
    .await
    .unwrap();
    let trusted = built.factory.resolve(&name, None).unwrap();
    assert!(
        trusted
            .catalog
            .allowed
            .contains(&noko_workflow::model::PluginId::new("noko/audio-segments").unwrap())
    );
    noko_workflow::validate::DefaultValidator
        .validate(
            trusted.definition.clone(),
            &noko_workflow::validate::ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .expect("staged media workflow must validate with its builtin catalog");
    let spy = Arc::new(Spy(Mutex::new(vec![])));
    let factory = Arc::new(FactoryWithSpy {
        inner: built.factory.clone(),
        spy: spy.clone(),
        expected: serde_json::to_value(&reference).unwrap(),
    });
    let execution = LocalExecution::from_parts(
        LocalSessionStore {
            store: store.store.clone(),
            locks: store.locks.clone(),
            database_path: store.database_path.clone(),
        },
        factory,
        built.monitored.clone(),
        built.identity.clone(),
    )
    .unwrap();
    let mut request = input();
    let launched_name = name.clone();
    request.workflow_name = name;
    let launched = execution
        .launch(request, LaunchControls::default())
        .await
        .unwrap();
    assert_eq!(launched.status, "completed");
    {
        let seen = spy.0.lock().unwrap();
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0]["sha256"], reference.sha256);
        assert_eq!(seen[0]["filePath"], reference.file_path.to_str().unwrap());
    }
    let id = SessionId::new(&launched.session_id).unwrap();
    let admitted = store
        .store
        .load_owned_snapshot_with_admission(&id, &execution.owner_id())
        .unwrap()
        .unwrap();
    assert_eq!(
        admitted.admission.unwrap()["artifactBinding"]["audio"][0]["sha256"],
        reference.sha256
    );
    let mut snapshot = store.store.load(&id).unwrap();
    snapshot.status = SessionStatus::Running;
    snapshot.current_step_id = Some(StepId::new("run").unwrap());
    store.store.save(&snapshot).unwrap();
    let trusted = built.factory.resolve(&launched_name, None).unwrap();
    let live_binding = built.factory.artifact_binding(&trusted).unwrap().unwrap();
    assert_eq!(live_binding["audio"][0]["sha256"], reference.sha256);
    std::fs::write(&reference.file_path, b"tampered").unwrap();
    assert!(built.factory.artifact_binding(&trusted).is_err());
    let result = execution
        .resume(
            ResumeSessionInput {
                workflow_id: "fixture".into(),
                session_id: id.to_string(),
                manager_session_id: None,
            },
            LaunchControls::default(),
        )
        .await;
    let rejection = result.err().expect("plugin recovery remains fenced");
    assert_eq!(rejection.code, "SESSION_CONTROL_UNAVAILABLE");
}
