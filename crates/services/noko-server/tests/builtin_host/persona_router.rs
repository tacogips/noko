use super::handover::Fixture;
use super::*;
use noko_clock::{FakeClock, InstantUtc};
use noko_graphql::execution::{
    ExecuteWorkflowInput, ExecutionPrincipal, ExecutionProvider, SqliteExecutionProvider,
    TrustedInboundEvent, TrustedInboundPersona,
};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_server::builtin_execution::{
    InlineCatalogFactory, InlineDispatchPorts, PersonaRouterAuthority, ServerNativeHost,
    catalog_execution_factory,
};
use noko_sqlitex::turso::params;
use noko_workflow::{
    model::{NodeId, PluginId},
    validate::PluginCatalog,
};
use std::os::unix::fs::PermissionsExt;

#[tokio::test]
async fn inbound_router_is_bound_to_host_event() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = root.join("workflows/fixture");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("workflow.json"), serde_json::to_vec(&json!({
        "id":"fixture", "nodes":[{"id":"n", "kind":"plugin", "pluginId":"noko/chat-persona-router", "version":"1", "config":{"personas":[{"id":"alpha"},{"id":"beta"}],"defaultPersonaId":"alpha"}}],
        "steps":[{"id":"s", "nodeId":"n"}]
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
    let clock = Arc::new(FakeClock::new(
        "2026-12-01T04:00:00Z".parse::<InstantUtc>().unwrap(),
    ));
    let id = WorkflowId::new("fixture").unwrap();
    let inline = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("fixture".into(), (origin.clone(), id.clone()))].into(),
        plugins: PluginCatalog {
            allowed: [PluginId::new("noko/chat-persona-router").unwrap()].into(),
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
                json!({"text":"spoof alpha"}),
            )]
            .into(),
        },
    });
    let mut config = ports(root, store.clone());
    config.grants.insert(
        (origin.clone(), id.clone()),
        WorkflowGrants {
            caller_ceiling: ScopeSet::new(["noko/chat-persona-router"]).unwrap(),
            persona_router: Some(PersonaRouterAuthority {
                caller: "owner-a".into(),
                tenant: "tenant-a".into(),
                scope: "room-a".into(),
                personas: ["alpha".into(), "beta".into()].into(),
            }),
            ..Default::default()
        },
    );
    let factory = catalog_execution_factory(
        inline,
        Arc::new(ServerNativeHost::new(BTreeMap::new())),
        config,
    )
    .unwrap();
    let provider = SqliteExecutionProvider::new(store.clone(), factory, Arc::new(SystemClock))
        .with_local_routes();
    let principal = ExecutionPrincipal::for_test("owner-a", noko_graphql::Scope::Operate, true);
    let input = ExecuteWorkflowInput {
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
    let event = TrustedInboundEvent {
        origin,
        workflow_id: id,
        receipt: "receipt-a".into(),
        caller: "owner-a".into(),
        tenant: "tenant-a".into(),
        scope: "room-a".into(),
        text: "hello beta".into(),
        reply: None,
        personas: vec![
            TrustedInboundPersona {
                id: "alpha".into(),
                scope: "room-a".into(),
            },
            TrustedInboundPersona {
                id: "beta".into(),
                scope: "room-a".into(),
            },
        ],
    };
    let missing = provider.execute_workflow(&principal, input.clone()).await;
    assert!(missing.is_err() || missing.unwrap().status != "completed");
    for altered in [
        {
            let mut e = event.clone();
            e.caller = "owner-b".into();
            e
        },
        {
            let mut e = event.clone();
            e.tenant = "tenant-b".into();
            e
        },
        {
            let mut e = event.clone();
            e.scope = "room-b".into();
            e
        },
        {
            let mut e = event.clone();
            e.origin = "other".into();
            e
        },
        {
            let mut e = event.clone();
            e.personas[1].id = "invented".into();
            e
        },
    ] {
        assert!(
            provider
                .execute_inbound_workflow(&principal, input.clone(), Some(altered))
                .await
                .is_err()
        );
    }
    let result = provider
        .execute_inbound_workflow(&principal, input.clone(), Some(event.clone()))
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    store
        .transaction(|tx| {
            let (outcome, terminal): (String, Option<i64>) = tx.connection().query_row(
            "SELECT outcome, terminal_at FROM workflow_inbound_receipt_state WHERE session_id=?1",
            params![&result.session_id], |row| Ok((row.get(0)?, row.get(1)?)),
        ).unwrap();
            assert_eq!(outcome, "no_effect");
            assert!(terminal.is_some());
            Ok(())
        })
        .unwrap();
    use noko_session::SessionStore;
    let snapshot = store
        .load(&noko_session::SessionId::new(&result.session_id).unwrap())
        .unwrap();
    assert_eq!(
        snapshot.executions[0].accepted_output.as_ref().unwrap()["target"],
        "beta"
    );
    assert!(
        provider
            .execute_inbound_workflow(&principal, input.clone(), Some(event.clone()))
            .await
            .is_err()
    );
    let mut alternate = event;
    alternate.receipt = "receipt-b".into();
    alternate.text = "please alpha".into();
    let alternate = provider
        .execute_inbound_workflow(&principal, input, Some(alternate))
        .await
        .unwrap();
    let snapshot = store
        .load(&noko_session::SessionId::new(&alternate.session_id).unwrap())
        .unwrap();
    assert_eq!(
        snapshot.executions[0].accepted_output.as_ref().unwrap()["target"],
        "alpha"
    );
}
