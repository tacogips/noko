use super::*;
use noko_graphql::{
    instance_views::InstanceViewAction,
    loop_views::LoopViewAction,
    session_views::{SessionViewAction, ViewScope},
};
use noko_session::{SessionId, SessionSnapshot, SessionStatus, SessionStore};
use noko_sqlitex::turso::params;
use serde_json::json;

fn admin_scope() -> ViewScope {
    ViewScope {
        owner: "test-admin".into(),
        allow_all_owners: true,
    }
}

fn context(root: &std::path::Path) -> Composition {
    let env = crate::composition::execution::resolve::test_support::isolated_config_env(root, "");
    Composition::from_parts(
        Default::default(),
        env,
        root.into(),
        root.into(),
        root.join("app"),
        root.join("noko"),
    )
}
fn fixture() -> (tempfile::TempDir, Composition, LocalSessionStore) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let ctx = context(&root);
    let store = LocalSessionStore::open(&ctx).unwrap();
    (dir, ctx, store)
}
fn save(
    store: &LocalSessionStore,
    name: &str,
    workflow: &str,
    created: chrono::DateTime<chrono::Utc>,
) {
    let id = SessionId::new(name).unwrap();
    store
        .store
        .save(&SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id,
            parent_session_id: None,
            workflow_id: noko_workflow::model::WorkflowId::new(workflow).unwrap(),
            status: SessionStatus::Completed,
            failure_kind: None,
            current_step_id: None,
            created_at: created,
            updated_at: created,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        })
        .unwrap();
}

#[test]
fn session_providers_project_and_filter_persisted_snapshots() {
    let (_dir, ctx, store) = fixture();
    let now = chrono::Utc::now();
    save(&store, "older", "flow", now - chrono::Duration::seconds(1));
    save(&store, "newer", "flow", now);
    save(&store, "other", "other", now);
    let views = views(&ctx, &store, "default");
    let list = views
        .sessions
        .list(&admin_scope(), json!({"workflow":"flow", "limit":1}))
        .unwrap();
    assert_eq!(list.as_array().unwrap().len(), 1);
    assert_eq!(list[0]["sessionId"], "newer");
    let detail = views
        .session
        .view(
            &admin_scope(),
            SessionViewAction::WorkflowSession,
            "older",
            false,
        )
        .unwrap();
    assert_eq!(detail["sessionId"], "older");
    let health = views
        .session
        .view(
            &admin_scope(),
            SessionViewAction::SessionHealth,
            "older",
            false,
        )
        .unwrap();
    assert_eq!(health["backendActivity"], "unknown");
    let progress = views
        .session
        .view(
            &admin_scope(),
            SessionViewAction::SessionProgress,
            "older",
            true,
        )
        .unwrap();
    assert!(progress.get("children").is_some());
    assert_eq!(
        views
            .session
            .view(
                &admin_scope(),
                SessionViewAction::WorkflowSession,
                "missing",
                false
            )
            .unwrap_err()
            .code,
        "SESSION_NOT_FOUND"
    );
}

#[test]
fn loop_providers_use_persisted_evidence_and_gate_diff() {
    let (_dir, ctx, store) = fixture();
    let views = views(&ctx, &store, "default");
    assert_eq!(
        views
            .loops
            .view(&admin_scope(), LoopViewAction::Sessions, json!({}))
            .unwrap(),
        json!([])
    );
    assert_eq!(
        views
            .loops
            .view(&admin_scope(), LoopViewAction::WorkflowStats, json!({}))
            .unwrap(),
        json!({"sessions":0,"gates":0})
    );
    let now = chrono::Utc::now();
    save(&store, "baseline", "flow", now);
    save(&store, "candidate", "flow", now);
    let snapshot = store
        .store
        .load(&SessionId::new("candidate").unwrap())
        .unwrap();
    let expected =
        serde_json::to_value(noko_loop::supporting::project_evidence(&snapshot, &[])).unwrap();
    assert_eq!(
        views
            .loops
            .view(
                &admin_scope(),
                LoopViewAction::Evidence,
                json!({"sessionId":"candidate"})
            )
            .unwrap(),
        expected
    );
    assert_eq!(
        views
            .loops
            .view(
                &admin_scope(),
                LoopViewAction::EvidenceDiff,
                json!({"sessionId":"candidate", "baselineSessionId":"baseline"})
            )
            .unwrap(),
        json!([])
    );
}

#[test]
fn instance_providers_persist_filter_redact_and_select_profile() {
    let (_dir, ctx, store) = fixture();
    let workflow = ctx.cwd.join("flow");
    std::fs::create_dir(&workflow).unwrap();
    std::fs::write(
        workflow.join("workflow.json"),
        r#"{"id":"flow","nodes":[]}"#,
    )
    .unwrap();
    crate::composition::execution::resolve::test_support::register_bundle(&store, &workflow);
    let views = views(&ctx, &store, "team");
    let created = views.instances.view(InstanceViewAction::Create, json!({"identity":"demo", "workflow":"flow", "configuration":{"environmentVariables":{"TOKEN":"value"}}})).unwrap();
    assert_eq!(
        created["configuration"]["environmentVariables"],
        json!(["TOKEN"])
    );
    assert!(!created.to_string().contains("value"));
    let listed = views
        .instances
        .view(InstanceViewAction::List, json!({}))
        .unwrap();
    assert_eq!(listed.as_array().unwrap().len(), 1);
    assert_eq!(
        views
            .instances
            .view(InstanceViewAction::Show, json!({"identity":"demo"}))
            .unwrap(),
        created
    );
    let updated = views
        .instances
        .view(
            InstanceViewAction::Update,
            json!({"identity":"demo", "displayName":"Example"}),
        )
        .unwrap();
    assert_eq!(updated["displayName"], "Example");
    assert!(
        views
            .instances
            .view(
                InstanceViewAction::Create,
                json!({"identity":"demo", "workflow":"flow"})
            )
            .is_err()
    );
    let default = super::views(&ctx, &store, "default");
    assert_eq!(
        default
            .instances
            .view(InstanceViewAction::List, json!({}))
            .unwrap(),
        json!([])
    );
    assert_eq!(
        views
            .instances
            .view(InstanceViewAction::Delete, json!({"identity":"demo"}))
            .unwrap()["removed"],
        true
    );
    assert!(
        views
            .instances
            .view(InstanceViewAction::Show, json!({"identity":"demo"}))
            .is_err()
    );
}

#[test]
fn owner_scopes_hide_foreign_and_unowned_sessions_and_children() {
    let (_dir, ctx, store) = fixture();
    let now = chrono::Utc::now();
    for name in ["owner-a", "owner-b", "legacy", "child-a", "child-b"] {
        save(&store, name, "flow", now);
    }
    for (id, owner) in [
        ("owner-a", "a"),
        ("owner-b", "b"),
        ("child-a", "a"),
        ("child-b", "b"),
    ] {
        store.store.transaction(|tx| {
            tx.connection().execute(
                "INSERT INTO workflow_execution_owners(session_id, owner, workflow_name) VALUES (?1, ?2, 'flow')",
                params![id, owner],
            ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
            Ok(())
        }).unwrap();
    }
    for name in ["child-a", "child-b"] {
        let mut child = store.store.load(&SessionId::new(name).unwrap()).unwrap();
        child.parent_session_id = Some(SessionId::new("owner-a").unwrap());
        store.store.save(&child).unwrap();
    }
    let views = views(&ctx, &store, "default");
    let scope = ViewScope {
        owner: "a".into(),
        allow_all_owners: false,
    };
    let list = views.sessions.list(&scope, json!({"limit": 100})).unwrap();
    assert_eq!(list.as_array().unwrap().len(), 2);
    for id in ["owner-b", "legacy"] {
        for action in [
            SessionViewAction::WorkflowSession,
            SessionViewAction::SessionProgress,
            SessionViewAction::SessionHealth,
        ] {
            assert_eq!(
                views
                    .session
                    .view(&scope, action, id, false)
                    .unwrap_err()
                    .code,
                "SESSION_NOT_FOUND"
            );
        }
        assert_eq!(
            views
                .loops
                .view(&scope, LoopViewAction::Evidence, json!({"sessionId":id}))
                .unwrap_err()
                .code,
            "SESSION_NOT_FOUND"
        );
        assert_eq!(
            views
                .loops
                .view(
                    &scope,
                    LoopViewAction::EvidenceDiff,
                    json!({"sessionId":"owner-a", "baselineSessionId":id})
                )
                .unwrap_err()
                .code,
            "SESSION_NOT_FOUND"
        );
        assert_eq!(
            views
                .loops
                .view(
                    &scope,
                    LoopViewAction::EvidenceDiff,
                    json!({"sessionId":id, "baselineSessionId":"owner-a"})
                )
                .unwrap_err()
                .code,
            "SESSION_NOT_FOUND"
        );
    }
    let progress = views
        .session
        .view(&scope, SessionViewAction::SessionProgress, "owner-a", true)
        .unwrap();
    let children = progress["children"].as_array().unwrap();
    assert_eq!(children.len(), 1);
    assert_eq!(children[0]["digest"]["sessionId"], "child-a");
    assert_eq!(
        views
            .sessions
            .list(&admin_scope(), json!({"limit": 100}))
            .unwrap()
            .as_array()
            .unwrap()
            .len(),
        5
    );
    assert_eq!(
        views
            .loops
            .view(&admin_scope(), LoopViewAction::Sessions, json!({}))
            .unwrap(),
        json!([])
    );
}

#[test]
fn mixed_owner_pinned_loops_resolve_each_admission() {
    use noko_registry::catalog::{WorkflowQuery, WorkflowScope};
    use noko_registry::{catalog::Catalog, mutable::MutableRegistry};
    let (_dir, ctx, store) = fixture();
    let source = ctx.cwd.join("source");
    std::fs::create_dir_all(&source).unwrap();
    std::fs::write(source.join("workflow.json"), r#"{"id":"flow","nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"review","nodeId":"n"}],"loop":{"gates":[{"id":"g","stepId":"review"}]}}"#).unwrap();
    let home = ctx.app_root.join("workflows");
    std::fs::create_dir_all(home.join("temporary-workflows")).unwrap();
    std::fs::create_dir_all(ctx.app_root.join("tmp")).unwrap();
    let registry =
        || MutableRegistry::new(home.join("temporary-workflows"), ctx.app_root.join("tmp"));
    let state = home.join("temporary-workflows/.registry-state");
    for path in [state.join("locks"), state.join("transactions")] {
        std::fs::create_dir_all(path).unwrap();
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for path in [&state, &state.join("transactions")] {
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
    }
    MutableRegistry::with_history_home(
        home.join("temporary-workflows"),
        ctx.app_root.join("tmp"),
        ctx.app_root.clone(),
    )
    .register("flow", &source, None, &|_| true)
    .unwrap();
    let catalog = Catalog::new(ctx.cwd.clone(), home.clone(), registry());
    let (_, bundle) = catalog
        .load_resolved(&WorkflowQuery {
            scope: WorkflowScope::User,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap();
    let pin = bundle.source_pin.unwrap();
    {
        let plugin_catalog = noko_workflow::validate::PluginCatalog::default();
        let vctx = noko_workflow::validate::ValidationContext {
            catalog: &plugin_catalog,
            actions: &[],
        };
        let raw_def = std::fs::read_to_string(source.join("workflow.json")).unwrap();
        let admitted =
            noko_store_sqlite::workflows::admit_workflow(&raw_def, "{}", &[], &vctx).unwrap();
        noko_store_sqlite::workflows::register_user_workflow(&store.store, &admitted, true)
            .unwrap();
    }
    let admission = json!({"workflowSource": {"originId":pin.origin_id,"mutableRegistryDigest":pin.mutable_registry_digest,"definitionRevision":pin.definition_revision}});
    for (name, owner) in [("local", "local-owner"), ("remote", "principal-a")] {
        let id = SessionId::new(name).unwrap();
        let now = chrono::Utc::now();
        let snapshot = SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id,
            parent_session_id: None,
            workflow_id: noko_workflow::model::WorkflowId::new("flow").unwrap(),
            status: SessionStatus::Completed,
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
        store
            .store
            .create_owned_snapshot_with_admission(&snapshot, owner, "flow", &admission)
            .unwrap();
    }
    save(&store, "unowned", "flow", chrono::Utc::now());
    let views = views(&ctx, &store, "default");
    for (owner, all, expected) in [
        ("admin", true, 2),
        ("principal-a", false, 1),
        ("principal-b", false, 0),
        ("local-probe", false, 0),
    ] {
        let scope = ViewScope {
            owner: owner.into(),
            allow_all_owners: all,
        };
        assert_eq!(
            views
                .loops
                .view(&scope, LoopViewAction::Sessions, json!({}))
                .unwrap()
                .as_array()
                .unwrap()
                .len(),
            expected
        );
        assert_eq!(
            views
                .loops
                .view(&scope, LoopViewAction::WorkflowStats, json!({}))
                .unwrap()["sessions"],
            expected
        );
        if expected == 0 {
            assert!(
                views
                    .sessions
                    .list(&scope, json!({}))
                    .unwrap()
                    .as_array()
                    .unwrap()
                    .is_empty()
            );
            for id in ["local", "remote"] {
                assert_eq!(
                    views
                        .session
                        .view(&scope, SessionViewAction::WorkflowSession, id, false)
                        .unwrap_err()
                        .code,
                    "SESSION_NOT_FOUND"
                );
            }
        }
    }
}
