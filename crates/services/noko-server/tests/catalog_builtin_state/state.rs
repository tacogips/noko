use crate::catalog_fixture::CatalogFixture;
use noko_server::builtin_execution::WorkflowGrants;
use noko_sqlitex::turso::params;
use serde_json::{Value, json};

const IDS: &[&str] = &[
    "noko/memory-save",
    "noko/memory-load",
    "noko/memory-update",
    "noko/memory-search",
    "noko/snapshot-store",
    "noko/snapshot-scan",
    "noko/snapshot-rotate",
    "noko/collection-checkpoint",
    "noko/durable-queue",
    "noko/routine-create",
    "noko/routine-list",
    "noko/routine-get",
    "noko/routine-update-status",
    "noko/routine-complete",
    "noko/routine-delete",
];

fn routine_root(f: &CatalogFixture) -> std::path::PathBuf {
    f.root
        .join(".noko/host-state/owners")
        .join(noko_memory::digest::sha256_hex(b"fixture-owner"))
        .join("routines")
        .join(noko_memory::digest::sha256_hex(b"flow"))
}

fn fixture() -> CatalogFixture {
    let grants = WorkflowGrants {
        memories: ["allowed".to_string()].into(),
        ..Default::default()
    };
    CatalogFixture::new().allowed_plugins(IDS).grants(grants)
}
fn workflow(f: &CatalogFixture, name: &str, id: &str, config: Value) {
    f.write_workflow(name, json!({"id":name,"nodes":[{"id":"n","kind":"plugin","pluginId":id,"version":"1","config":config}],"steps":[{"id":"n","nodeId":"n"}]}));
}
async fn call(f: &mut CatalogFixture, name: &str, id: &str, config: Value, input: Value) -> Value {
    workflow(f, name, id, config);
    let result = f
        .launch(name, [("n".into(), input)].into())
        .await
        .unwrap_or_else(|e| panic!("{id}: {e:?}"));
    assert_eq!(result.status, "completed", "{id}");
    f.outputs("n")[0].clone()
}

#[tokio::test]
async fn memory_actions_reopen_and_isolation() {
    let mut f = fixture();
    let saved = call(
        &mut f,
        "flow",
        "noko/memory-save",
        json!({}),
        json!({"memoryId":"allowed","payload":{"text":"synthetic"},"tags":["tag"]}),
    )
    .await;
    let id = saved["record"]["recordId"].clone();
    f = f.reopen();
    let found = call(
        &mut f,
        "flow",
        "noko/memory-search",
        json!({}),
        json!({"memoryId":"allowed","tags":["tag"],"matchPatterns":["synthetic"],"limit":1}),
    )
    .await;
    assert_eq!(found["records"].as_array().unwrap().len(), 1);
    call(
        &mut f,
        "flow",
        "noko/memory-update",
        json!({}),
        json!({"memoryId":"allowed","recordId":id,"payload":{"text":"updated"}}),
    )
    .await;
    refused(
        &mut f,
        "noko/memory-search",
        json!({}),
        json!({"memoryId":"allowed","matchPatterns":["("]}),
    )
    .await;
    let loaded = call(
        &mut f,
        "flow",
        "noko/memory-load",
        json!({}),
        json!({"memoryId":"allowed"}),
    )
    .await;
    assert_eq!(loaded["records"][0]["payload"]["text"], "updated");
    let other = call(
        &mut f,
        "other",
        "noko/memory-load",
        json!({}),
        json!({"memoryId":"allowed"}),
    )
    .await;
    assert_eq!(other["records"].as_array().unwrap().len(), 0);
}

#[tokio::test]
async fn snapshot_store_scan_rotate_reopen() {
    let mut f = fixture();
    let storage = json!({"memoryId":"allowed"});
    let first = call(
        &mut f,
        "flow",
        "noko/snapshot-store",
        json!({"action":"commit","storage":storage,"expectedHead":null,"value":42}),
        json!({}),
    )
    .await;
    let head = first["head"].clone();
    call(
        &mut f,
        "flow",
        "noko/snapshot-store",
        json!({"action":"retain","storage":storage,"label":"a","expectedHead":head}),
        json!({}),
    )
    .await;
    let scan = call(
        &mut f,
        "flow",
        "noko/snapshot-scan",
        json!({"storage":storage}),
        json!({}),
    )
    .await;
    assert_eq!(scan["pages"][0][0]["label"], "a");
    let rotated = call(
        &mut f,
        "flow",
        "noko/snapshot-rotate",
        json!({"storage":storage,"keep":1}),
        json!({}),
    )
    .await;
    assert_eq!(rotated["retained"], 1);
    f = f.reopen();
    let read = call(
        &mut f,
        "flow",
        "noko/snapshot-store",
        json!({"action":"load","storage":storage}),
        json!({}),
    )
    .await;
    assert_eq!(read["value"], 42);
}

#[tokio::test]
async fn checkpoint_reopens() {
    let mut f = fixture();
    let record = call(&mut f,"flow","noko/collection-checkpoint",json!({"action":"record","key":"k","expectedRevision":0,"items":[{"id":"a","version":"1"}],"cursor":"next"}),json!({})).await;
    assert_eq!(record["pendingCount"], 1);
    f = f.reopen();
    let loaded = call(
        &mut f,
        "flow",
        "noko/collection-checkpoint",
        json!({"action":"load","key":"k"}),
        json!({}),
    )
    .await;
    assert_eq!(loaded["pendingCount"], 1);
    assert_eq!(loaded["revision"], 1);
}

#[tokio::test]
async fn queue_claim_ack_reopens() {
    let mut f = fixture();
    let storage = json!({"memoryId":"allowed"});
    let enqueued = call(
        &mut f,
        "flow",
        "noko/durable-queue",
        json!({"action":"enqueue","storage":storage,"requestId":"e","value":42}),
        json!({}),
    )
    .await;
    assert_eq!(enqueued["status"], "enqueued");
    f = f.reopen();
    let claimed = call(
        &mut f,
        "flow",
        "noko/durable-queue",
        json!({"action":"consume","storage":storage,"requestId":"c"}),
        json!({}),
    )
    .await;
    assert_eq!(claimed["value"], 42);
    f = f.reopen();
    let busy = call(
        &mut f,
        "flow",
        "noko/durable-queue",
        json!({"action":"consume","storage":storage,"requestId":"other"}),
        json!({}),
    )
    .await;
    assert_eq!(busy["status"], "busy");
    call(
        &mut f,
        "flow",
        "noko/durable-queue",
        json!({"action":"ack","storage":storage,"requestId":"c"}),
        json!({}),
    )
    .await;
    f = f.reopen();
    let empty = call(
        &mut f,
        "flow",
        "noko/durable-queue",
        json!({"action":"consume","storage":storage,"requestId":"other"}),
        json!({}),
    )
    .await;
    assert_eq!(empty["status"], "empty");
}

#[tokio::test]
async fn routine_lifecycle_reopens() {
    let mut f = fixture();
    let created = call(
        &mut f,
        "flow",
        "noko/routine-create",
        json!({}),
        json!({"name":"synthetic","workflowName":"flow","task":"test","every":"1h"}),
    )
    .await;
    let id = created["routineId"].clone();
    assert!(created["routine"].get("eventRoot").is_none());
    assert!(routine_root(&f).is_dir());
    f = f.reopen();
    let list = call(&mut f, "flow", "noko/routine-list", json!({}), json!({})).await;
    assert_eq!(list["count"], 1);
    let got = call(
        &mut f,
        "flow",
        "noko/routine-get",
        json!({}),
        json!({"routineId":id}),
    )
    .await;
    assert_eq!(got["routineId"], id);
    let updated = call(
        &mut f,
        "flow",
        "noko/routine-update-status",
        json!({}),
        json!({"routineId":id,"status":"disabled"}),
    )
    .await;
    assert_eq!(updated["status"], "disabled");
    let completed = call(
        &mut f,
        "flow",
        "noko/routine-complete",
        json!({}),
        json!({"routineId":id}),
    )
    .await;
    assert_eq!(completed["completed"], true);
    let deleted = call(
        &mut f,
        "flow",
        "noko/routine-delete",
        json!({}),
        json!({"routineId":id}),
    )
    .await;
    assert_eq!(deleted["deleted"], true);
}

async fn refused(f: &mut CatalogFixture, id: &str, config: Value, input: Value) {
    workflow(f, "flow", id, config);
    let error = match f.launch("flow", [("n".into(), input)].into()).await {
        Ok(_) => panic!("{id} unexpectedly succeeded"),
        Err(error) => error,
    };
    assert_eq!(error.code, "EXECUTION_FAILED", "{id}: {}", error.message);
}

#[tokio::test]
async fn conflicts_and_bounded_queue_are_refused() {
    let mut f = fixture();
    let storage = json!({"memoryId":"allowed"});
    call(
        &mut f,
        "flow",
        "noko/snapshot-store",
        json!({"action":"commit","storage":storage,"expectedHead":null,"value":1}),
        json!({}),
    )
    .await;
    refused(
        &mut f,
        "noko/snapshot-store",
        json!({"action":"commit","storage":storage,"expectedHead":null,"value":2}),
        json!({}),
    )
    .await;
    call(
        &mut f,
        "flow",
        "noko/collection-checkpoint",
        json!({"action":"record","key":"k","expectedRevision":0,"items":[],"cursor":"next"}),
        json!({}),
    )
    .await;
    refused(
        &mut f,
        "noko/collection-checkpoint",
        json!({"action":"record","key":"k","expectedRevision":0,"items":[],"cursor":"next"}),
        json!({}),
    )
    .await;
    for i in 0..256 {
        call(
            &mut f,
            "flow",
            "noko/durable-queue",
            json!({"action":"enqueue","storage":storage,"requestId":format!("e{i}"),"value":i}),
            json!({}),
        )
        .await;
    }
    refused(
        &mut f,
        "noko/durable-queue",
        json!({"action":"enqueue","storage":storage,"requestId":"overflow","value":0}),
        json!({}),
    )
    .await;
}

#[tokio::test]
async fn catalog_grant_denies_each_family_without_side_effects() {
    for (id, config, input) in [
        (
            "noko/memory-save",
            json!({}),
            json!({"memoryId":"allowed","payload":"denied"}),
        ),
        (
            "noko/routine-create",
            json!({}),
            json!({"name":"denied","workflowName":"flow","task":"test","every":"1h"}),
        ),
        (
            "noko/snapshot-store",
            json!({"action":"commit","storage":{"memoryId":"allowed"},"expectedHead":null,"value":"denied"}),
            json!({}),
        ),
        (
            "noko/collection-checkpoint",
            json!({"action":"record","key":"k","expectedRevision":0,"items":[],"cursor":"next"}),
            json!({}),
        ),
        (
            "noko/durable-queue",
            json!({"action":"enqueue","storage":{"memoryId":"allowed"},"requestId":"e","value":"denied"}),
            json!({}),
        ),
    ] {
        let mut f = fixture().allowed_plugins(&["noko/kv-get"]);
        workflow(&f, "flow", id, config);
        let error = match f.launch("flow", [("n".into(), input)].into()).await {
            Ok(_) => panic!("{id} was admitted"),
            Err(error) => error,
        };
        assert_eq!(error.code, "INVALID_EXECUTION", "{id}: {}", error.message);
        assert_eq!(error.message, "Workflow failed validation");
        f = f.reopen().allowed_plugins(IDS);
        let (read_id, config, input, field) = match id {
            "noko/memory-save" => (
                "noko/memory-load",
                json!({}),
                json!({"memoryId":"allowed"}),
                "records",
            ),
            "noko/routine-create" => ("noko/routine-list", json!({}), json!({}), "routines"),
            "noko/snapshot-store" => (
                "noko/snapshot-store",
                json!({"action":"load","storage":{"memoryId":"allowed"}}),
                json!({}),
                "found",
            ),
            "noko/collection-checkpoint" => (
                "noko/collection-checkpoint",
                json!({"action":"load","key":"k"}),
                json!({}),
                "revision",
            ),
            _ => (
                "noko/durable-queue",
                json!({"action":"consume","storage":{"memoryId":"allowed"},"requestId":"c"}),
                json!({}),
                "status",
            ),
        };
        let out = call(&mut f, "flow", read_id, config, input).await;
        match field {
            "records" | "routines" => assert!(out[field].as_array().unwrap().is_empty()),
            "found" => assert_eq!(out[field], false),
            "revision" => assert_eq!(out[field], 0),
            _ => assert_eq!(out[field], "empty"),
        }
    }
}

#[tokio::test]
async fn memory_node_scoped_indexed_query() {
    let mut f = fixture();
    for (node, text) in [("first", "wanted"), ("second", "other")] {
        call(
            &mut f,
            "flow",
            "noko/memory-save",
            json!({}),
            json!({"memoryId":"allowed","nodeId":node,"payload":{"text":text}}),
        )
        .await;
    }
    f = f.reopen();
    let result = call(
        &mut f,
        "flow",
        "noko/memory-search",
        json!({}),
        json!({"memoryId":"allowed","nodeScope":"first","limit":1}),
    )
    .await;
    assert_eq!(result["records"].as_array().unwrap().len(), 1);
    assert_eq!(result["records"][0]["nodeId"], "first");
    assert_eq!(result["records"][0]["payload"]["text"], "wanted");
}

#[tokio::test]
async fn routine_workflow_deactivation_without_grant_is_refused() {
    let mut f = fixture();
    let created = call(&mut f, "flow", "noko/routine-create", json!({}), json!({"name":"synthetic","workflowName":"flow","task":"test","every":"1h","deactivateWorkflowOnCompletion":true})).await;
    refused(
        &mut f,
        "noko/routine-complete",
        json!({}),
        json!({"routineId":created["routineId"]}),
    )
    .await;
    assert!(
        f.last_session_failure_reasons()
            .iter()
            .any(|reason| reason.contains("deactivation is not granted"))
    );
    let catalog = noko_registry::catalog::Catalog::new(
        f.root.join("project"),
        f.root.clone(),
        noko_registry::mutable::MutableRegistry::new(
            f.root.join("temporary-workflows"),
            f.root.join("temporary"),
        ),
    );
    let query = noko_registry::catalog::WorkflowQuery {
        scope: noko_registry::catalog::WorkflowScope::Auto,
        name: "flow".into(),
        origin_id: None,
        include_deactivated: true,
    };
    assert!(catalog.resolve(&query).unwrap().candidate.active);
    f = f.reopen();
    let current = call(
        &mut f,
        "flow",
        "noko/routine-get",
        json!({}),
        json!({"routineId":created["routineId"]}),
    )
    .await;
    assert_eq!(current["routine"]["status"], "active");
}

#[tokio::test]
async fn granted_routine_completion_deactivates_workflow_after_reopen() {
    use noko_registry::{
        catalog::{Catalog, WorkflowQuery, WorkflowScope},
        mutable::MutableRegistry,
        service::RegistryService,
    };
    use std::sync::Arc;
    let base = fixture();
    let registry = MutableRegistry::new(
        base.root.join("temporary-workflows"),
        base.root.join("temporary"),
    );
    let catalog = Arc::new(Catalog::new(
        base.root.join("project"),
        base.root.clone(),
        registry.clone(),
    ));
    let grant = WorkflowGrants {
        routine_deactivation: Some(Arc::new(RegistryService::with_shared_catalog(
            registry,
            catalog.clone(),
        ))),
        ..Default::default()
    };
    let mut f = base.grants(grant);
    let directory = f.root.join("temporary-workflows/flow");
    std::fs::create_dir(&directory).unwrap();
    let write = |id: &str| {
        std::fs::write(directory.join("workflow.json"), serde_json::to_vec(&json!({"id":"flow","nodes":[{"id":"n","kind":"plugin","pluginId":id,"version":"1","config":{}}],"steps":[{"id":"n","nodeId":"n"}]})).unwrap()).unwrap()
    };
    write("noko/routine-create");
    f.launch("flow", [("n".into(), json!({"name":"synthetic","workflowName":"flow","task":"test","every":"1h","deactivateWorkflowOnCompletion":true}))].into()).await.unwrap();
    let created = f.outputs("n")[0].clone();
    write("noko/routine-complete");
    f.launch(
        "flow",
        [("n".into(), json!({"routineId":created["routineId"]}))].into(),
    )
    .await
    .unwrap();
    let completed = f.outputs("n")[0].clone();
    assert_eq!(completed["completed"], true);
    assert!(
        completed["diagnostics"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v == "workflow=flow deactivated")
    );
    f = f.reopen();
    let reopened = Catalog::new(
        f.root.join("project"),
        f.root.clone(),
        MutableRegistry::new(f.root.join("temporary-workflows"), f.root.join("temporary")),
    );
    let query = WorkflowQuery {
        scope: WorkflowScope::User,
        name: "flow".into(),
        origin_id: Some(
            catalog
                .resolve(&WorkflowQuery {
                    scope: WorkflowScope::User,
                    name: "flow".into(),
                    origin_id: None,
                    include_deactivated: true,
                })
                .unwrap()
                .candidate
                .origin_id,
        ),
        include_deactivated: true,
    };
    assert!(!reopened.resolve(&query).unwrap().candidate.active);
}

#[tokio::test]
async fn checkpoint_is_isolated_by_owner() {
    let mut f = fixture().principal("owner-a");
    call(&mut f, "flow", "noko/collection-checkpoint", json!({"action":"record","key":"owner-key","expectedRevision":0,"items":[],"cursor":"next"}), json!({})).await;
    f = f.reopen().principal("owner-b");
    let other = call(
        &mut f,
        "flow",
        "noko/collection-checkpoint",
        json!({"action":"load","key":"owner-key"}),
        json!({}),
    )
    .await;
    assert_eq!(other["revision"], 0);
    f = f.reopen().principal("owner-a");
    let original = call(
        &mut f,
        "flow",
        "noko/collection-checkpoint",
        json!({"action":"load","key":"owner-key"}),
        json!({}),
    )
    .await;
    assert_eq!(original["revision"], 1);
}

#[tokio::test]
async fn routines_are_isolated_by_owner_and_workflow() {
    let mut f = fixture().principal("owner-a");
    call(
        &mut f,
        "flow",
        "noko/routine-create",
        json!({}),
        json!({"name":"one","workflowName":"flow","task":"test","every":"1h"}),
    )
    .await;
    let other_workflow = call(&mut f, "other", "noko/routine-list", json!({}), json!({})).await;
    assert_eq!(other_workflow["count"], 0);
    f = f.reopen().principal("owner-b");
    let other_owner = call(&mut f, "flow", "noko/routine-list", json!({}), json!({})).await;
    assert_eq!(other_owner["count"], 0);
    f = f.reopen().principal("owner-a");
    let original = call(&mut f, "flow", "noko/routine-list", json!({}), json!({})).await;
    assert_eq!(original["count"], 1);
}

#[tokio::test]
async fn routine_create_rejects_foreign_deactivation_target_before_persistence() {
    let mut f = fixture();
    refused(&mut f, "noko/routine-create", json!({}), json!({"name":"bad","workflowName":"other","task":"test","every":"1h","deactivateWorkflowOnCompletion":true})).await;
    assert!(
        f.last_session_failure_reasons()
            .iter()
            .any(|reason| reason.contains("workflow is outside the grant"))
    );
    let list = call(&mut f, "flow", "noko/routine-list", json!({}), json!({})).await;
    assert_eq!(list["count"], 0);
}

#[tokio::test]
async fn ungranted_routine_completion_accepts_rendered_non_deactivating_config() {
    let mut f = fixture();
    let created = call(
        &mut f,
        "flow",
        "noko/routine-create",
        json!({}),
        json!({"name":"synthetic","workflowName":"flow","task":"test","every":"1h"}),
    )
    .await;
    let completed = call(
        &mut f,
        "flow",
        "noko/routine-complete",
        json!({"routineId":"{{input.selected}}"}),
        json!({"selected":created["routineId"]}),
    )
    .await;
    assert_eq!(completed["completed"], true);
}

#[tokio::test]
async fn routine_complete_rejects_foreign_legacy_deactivation_target() {
    let mut f = fixture();
    let created = call(
        &mut f,
        "flow",
        "noko/routine-create",
        json!({}),
        json!({"name":"synthetic","workflowName":"flow","task":"test","every":"1h"}),
    )
    .await;
    assert!(created["routine"].get("eventRoot").is_none());
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&routine_root(&f)).unwrap(),
    );
    store.transaction(|tx| {
        tx.connection().execute("UPDATE routines SET record = json_set(record, '$.workflow', 'other', '$.deactivate_workflow_on_completion', json('true')) WHERE id = ?1", params![created["routineId"].as_str().unwrap()]).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        Ok(())
    }).unwrap();
    refused(
        &mut f,
        "noko/routine-complete",
        json!({}),
        json!({"routineId":created["routineId"]}),
    )
    .await;
    assert!(
        f.last_session_failure_reasons()
            .iter()
            .any(|reason| reason.contains("workflow is outside the grant"))
    );
    let current = call(
        &mut f,
        "flow",
        "noko/routine-get",
        json!({}),
        json!({"routineId":created["routineId"]}),
    )
    .await;
    assert_eq!(current["routine"]["status"], "active");
}
