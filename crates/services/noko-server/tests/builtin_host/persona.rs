use super::handover::Fixture;
use super::*;
use noko_clock::{FakeClock, InstantUtc};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_server::builtin_execution::{
    InlineCatalogFactory, InlineDispatchPorts, PersonaMemoryAuthority, ServerNativeHost,
    catalog_execution_factory,
};
use noko_session::{PluginAuthoredContext, PluginExecutionRequest};
use noko_workflow::{
    model::{NodeId, PluginId},
    plugin::AuthorizedPluginTarget,
    validate::{DefaultValidator, PluginCatalog, ValidationContext},
};
use std::os::unix::fs::PermissionsExt;

#[tokio::test]
async fn catalog_owner_bound_persona_driver_persists_and_denies_wrong_identity() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = root.join("workflows/fixture");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("workflow.json"), serde_json::to_vec(&json!({
        "id":"fixture", "nodes":[{"id":"n", "kind":"plugin", "pluginId":"noko/chat-persona-memory-write", "version":"1"}, {"id":"read", "kind":"plugin", "pluginId":"noko/chat-persona-memory-read", "version":"1"}],
        "steps":[{"id":"s", "nodeId":"n"}, {"id":"read", "nodeId":"read"}],
        "transitions":[{"fromStepId":"s", "target":{"kind":"local", "toStepId":"read"}}]
    })).unwrap()).unwrap();
    std::fs::create_dir_all(root.join("project")).unwrap();
    std::fs::create_dir_all(root.join("temporary-workflows/.registry-state/locks")).unwrap();
    std::fs::create_dir_all(root.join("temporary-workflows/.registry-state/transactions")).unwrap();
    std::fs::set_permissions(
        root.join("temporary-workflows/.registry-state"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    std::fs::create_dir_all(root.join("temporary")).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.join("temporary")),
    ));
    let origin = catalog
        .resolve(&WorkflowQuery {
            scope: WorkflowScope::User,
            name: "fixture".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let now: InstantUtc = "2026-12-01T04:00:00Z".parse().unwrap();
    let clock = Arc::new(FakeClock::new(now));
    let id = WorkflowId::new("fixture").unwrap();
    let inline = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("fixture".into(), (origin.clone(), id.clone()))].into(),
        plugins: PluginCatalog {
            allowed: [
                "noko/chat-persona-memory-read",
                "noko/chat-persona-memory-write",
            ]
            .into_iter()
            .map(|s| PluginId::new(s).unwrap())
            .collect(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock,
            monitored: Arc::new(Fixture),
            monitored_factory: None,
            output: Arc::new(Fixture),
            projector: Arc::new(Fixture),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: [(
                (origin.clone(), id.clone(), NodeId::new("n").unwrap()),
                json!({"replyText":"Runner reply", "memoryEntries":["Runner memory"]}),
            )]
            .into(),
        },
    });
    let grant = WorkflowGrants {
        memories: ["memory-a".into()].into(),
        caller_ceiling: ScopeSet::new([
            "noko/chat-persona-memory-read",
            "noko/chat-persona-memory-write",
        ])
        .unwrap(),
        persona_memory: Some(PersonaMemoryAuthority {
            owner: "owner-a".into(),
            bot_id: "bot-a".into(),
            memory_id: "memory-a".into(),
            scope: "room-a".into(),
        }),
        ..Default::default()
    };
    let mut wrong_origin = ports(root.clone(), store.clone());
    wrong_origin
        .grants
        .insert(("invented-other-origin".into(), id.clone()), grant.clone());
    assert!(
        catalog_execution_factory(
            inline.clone(),
            Arc::new(ServerNativeHost::new(BTreeMap::new())),
            wrong_origin
        )
        .is_err()
    );
    let mut config = ports(root.clone(), store.clone());
    config
        .grants
        .insert((origin.clone(), id.clone()), grant.clone());
    let factory = catalog_execution_factory(
        inline.clone(),
        Arc::new(ServerNativeHost::new(BTreeMap::new())),
        config,
    )
    .unwrap();
    let provider = noko_graphql::execution::SqliteExecutionProvider::new(
        store.clone(),
        factory.clone(),
        Arc::new(SystemClock),
    )
    .with_local_routes();
    let principal = noko_graphql::execution::ExecutionPrincipal::for_test(
        "owner-a",
        noko_graphql::Scope::Operate,
        true,
    );
    let input = noko_graphql::execution::ExecuteWorkflowInput {
        topic: None,
        workflow_name: "fixture".into(),
        runtime_variables: None,
        instance_identity: None,
        node_patch: None,
        max_steps: None,
        max_concurrency: None,
        max_loop_iterations: None,
        disable_default_loop_guard: None,
        default_timeout_ms: None,
        bot_id: None,
        stall_recovery: None,
    };
    use noko_graphql::execution::ExecutionProvider;
    use noko_session::SessionStore;
    let result = provider.execute_workflow(&principal, input).await.unwrap();
    let snapshot = store
        .load(&noko_session::SessionId::new(&result.session_id).unwrap())
        .unwrap();
    assert_eq!(snapshot.executions.len(), 2);
    assert_eq!(
        snapshot.executions[1].accepted_output.as_ref().unwrap()["records"][0]["content"],
        "Runner memory"
    );
    let trusted = factory.resolve("fixture", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .unwrap();
    assert!(factory.driver(&workflow, &trusted.payloads).is_err());
    assert!(
        factory
            .driver_for_owner(
                &workflow,
                &trusted.payloads,
                &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("owner-b")
            )
            .is_err()
    );
    let target = |id: &str| AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new(id).unwrap(),
    };
    let request = PluginExecutionRequest {
        operation_id: "synthetic-op".into(),
        input: json!({"replyText":"Fixture reply", "memoryEntries":["Fixture memory"], "botId":"forged-bot", "scope":"forged-room"}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let driver = factory
        .driver_for_owner(
            &workflow,
            &trusted.payloads,
            &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("owner-a"),
        )
        .unwrap();
    let executor = driver.plugin_executor.unwrap();
    let written = executor
        .execute_for_workflow(
            &target("noko/chat-persona-memory-write"),
            &request,
            PluginAuthoredContext::default(),
            &id,
        )
        .await
        .unwrap();
    let memory = &written.output["payload"]["memory"];
    assert_eq!(memory["personaId"], "bot-a");
    assert_eq!(memory["entriesWritten"], 1);
    drop(executor);
    drop(factory);
    let reopened_store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let mut reopened_config = ports(root.clone(), reopened_store);
    reopened_config
        .grants
        .insert((origin.clone(), id.clone()), grant.clone());
    let reopened_factory = catalog_execution_factory(
        inline.clone(),
        Arc::new(ServerNativeHost::new(BTreeMap::new())),
        reopened_config,
    )
    .unwrap();
    let reopened = reopened_factory
        .driver_for_owner(
            &workflow,
            &trusted.payloads,
            &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("owner-a"),
        )
        .unwrap();
    let loaded = reopened
        .plugin_executor
        .unwrap()
        .execute_for_workflow(
            &target("noko/chat-persona-memory-read"),
            &request,
            PluginAuthoredContext::default(),
            &id,
        )
        .await
        .unwrap();
    assert_eq!(loaded.output["records"][0]["content"], "Fixture memory");
    for (bot, scope) in [("bot-b", "room-a"), ("bot-a", "room-b")] {
        let mut other_grant = grant.clone();
        let persona = other_grant.persona_memory.as_mut().unwrap();
        persona.bot_id = bot.into();
        persona.scope = scope.into();
        let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
        let mut other_config = ports(root.clone(), store);
        other_config
            .grants
            .insert((origin.clone(), id.clone()), other_grant);
        let other_factory = catalog_execution_factory(
            inline.clone(),
            Arc::new(ServerNativeHost::new(BTreeMap::new())),
            other_config,
        )
        .unwrap();
        let driver = other_factory
            .driver_for_owner(
                &workflow,
                &trusted.payloads,
                &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("owner-a"),
            )
            .unwrap();
        let other = driver
            .plugin_executor
            .unwrap()
            .execute_for_workflow(
                &target("noko/chat-persona-memory-read"),
                &request,
                PluginAuthoredContext::default(),
                &id,
            )
            .await
            .unwrap();
        assert_eq!(other.output["memoryRecordCount"], 0);
    }
}
