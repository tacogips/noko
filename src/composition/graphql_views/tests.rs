use super::*;
use noko_graphql::{
    instance_views::InstanceViewAction, loop_views::LoopViewAction,
    session_views::SessionViewAction,
};
use noko_session::{SessionId, SessionSnapshot, SessionStatus, SessionStore};
use serde_json::json;

fn context(root: &std::path::Path) -> Composition {
    Composition {
        parity_overrides: Default::default(),
        env: Default::default(),
        home: root.into(),
        cwd: root.into(),
        app_root: root.join("app"),
        executable: root.join("noko"),
    }
}
fn fixture() -> (tempfile::TempDir, Composition, LocalSessionStore) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let ctx = context(&root);
    let store = LocalSessionStore::open(None, &ctx).unwrap();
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
        .list(json!({"workflow":"flow", "limit":1}))
        .unwrap();
    assert_eq!(list.as_array().unwrap().len(), 1);
    assert_eq!(list[0]["sessionId"], "newer");
    let detail = views
        .session
        .view(SessionViewAction::WorkflowSession, "older", false)
        .unwrap();
    assert_eq!(detail["sessionId"], "older");
    let health = views
        .session
        .view(SessionViewAction::SessionHealth, "older", false)
        .unwrap();
    assert_eq!(health["backendActivity"], "unknown");
    let progress = views
        .session
        .view(SessionViewAction::SessionProgress, "older", true)
        .unwrap();
    assert!(progress.get("children").is_some());
    assert_eq!(
        views
            .session
            .view(SessionViewAction::WorkflowSession, "missing", false)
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
            .view(LoopViewAction::Sessions, json!({}))
            .unwrap(),
        json!([])
    );
    assert_eq!(
        views
            .loops
            .view(LoopViewAction::WorkflowStats, json!({}))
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
            .view(LoopViewAction::Evidence, json!({"sessionId":"candidate"}))
            .unwrap(),
        expected
    );
    assert_eq!(
        views
            .loops
            .view(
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
