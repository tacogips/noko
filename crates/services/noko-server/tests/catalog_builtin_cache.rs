#![cfg(unix)]
#[path = "support/catalog_fixture.rs"]
mod catalog_fixture;

use catalog_fixture::CatalogFixture;
use noko_server::builtin_execution::WorkflowGrants;
use serde_json::{Value, json};

const IDS: [&str; 9] = [
    "noko/cache-configure",
    "noko/cache-delete",
    "noko/cache-exchange",
    "noko/cache-get",
    "noko/cache-maintain",
    "noko/cache-protect",
    "noko/cache-prune",
    "noko/cache-put",
    "noko/cache-reconcile",
];

fn fixture() -> CatalogFixture {
    let grants = WorkflowGrants {
        cache_scopes: [
            "x-gateway-test".into(),
            "x-plugin-test".into(),
            "normal-scope".into(),
        ]
        .into(),
        maintenance_cache_ids: ["retrieval-cache".into(), "x-gateway-test".into()].into(),
        ..Default::default()
    };
    CatalogFixture::new()
        .allowed_plugins(&IDS)
        .grants(grants)
        .caller_ceiling(&IDS)
}

async fn run(
    fixture: &mut CatalogFixture,
    workflow: &str,
    id: &str,
    input: Value,
) -> (String, Vec<Value>) {
    fixture.write_workflow(workflow, json!({"id":workflow,"nodes":[{"id":"n","kind":"plugin","pluginId":id}],"steps":[{"id":"step","nodeId":"n"}]}));
    let result = fixture
        .launch(workflow, [("n".into(), input)].into())
        .await
        .unwrap();
    let outputs = fixture.outputs("step");
    (result.status, outputs)
}

async fn rejected(fixture: &mut CatalogFixture, workflow: &str, id: &str, input: Value) {
    fixture.write_workflow(workflow, json!({"id":workflow,"nodes":[{"id":"n","kind":"plugin","pluginId":id}],"steps":[{"id":"step","nodeId":"n"}]}));
    let error = match fixture.launch(workflow, [("n".into(), input)].into()).await {
        Err(error) => error,
        Ok(result) => panic!("{id} unexpectedly accepted: {}", result.status),
    };
    assert_eq!(error.code, "EXECUTION_FAILED", "{id}: {}", error.message);
    assert_eq!(error.message, "Workflow execution failed", "{id}");
    assert!(
        fixture
            .last_session_failure_reasons()
            .iter()
            .any(|reason| reason.contains("invalid or unauthorized cache operation")),
        "{id}: {:?}",
        fixture.last_session_failure_reasons()
    );
}

async fn success(fixture: &mut CatalogFixture, workflow: &str, id: &str, input: Value) -> Value {
    let (status, outputs) = run(fixture, workflow, id, input).await;
    assert_eq!(status, "completed", "{id}");
    assert_eq!(outputs.len(), 1, "{id}");
    outputs[0].clone()
}

fn put_input() -> Value {
    json!({"key":"item","fetchedAt":chrono::Utc::now().to_rfc3339(),"payload":{"value":42}})
}

#[tokio::test]
async fn cache_operations_persist_and_isolate_workflows() {
    let mut f = fixture();
    let configured = success(&mut f, "flow", IDS[0], json!({"ttlSeconds":3600})).await;
    assert_eq!(configured["stats"]["policy"]["ttlSeconds"], 3600);
    f = f.reopen();
    let put = success(&mut f, "flow", IDS[7], put_input()).await;
    assert_eq!(put["stats"]["policy"]["ttlSeconds"], 3600);
    assert_eq!(put["results"][0]["status"], "stored");
    let revision = put["results"][0]["entry"]["revision"]
        .as_str()
        .unwrap()
        .to_owned();
    f = f.reopen();
    let get = success(&mut f, "flow", IDS[3], json!({"key":"item"})).await;
    assert_eq!(get["results"][0]["entry"]["payload"], json!({"value":42}));
    let other = success(&mut f, "other", IDS[3], json!({"key":"item"})).await;
    assert_eq!(other["results"][0]["status"], "miss");
    let protected = success(
        &mut f,
        "flow",
        IDS[5],
        json!({"entries":[{"key":"item","revision":revision,"protectFromEviction":true}]}),
    )
    .await;
    assert_eq!(protected["results"][0]["status"], "protected");
    f = f.reopen();
    let protected_get = success(&mut f, "flow", IDS[3], json!({"key":"item"})).await;
    assert_eq!(
        protected_get["results"][0]["entry"]["protectFromEviction"],
        true
    );
    let reconciled = success(&mut f, "flow", IDS[8], json!({"references":[]})).await;
    assert_eq!(reconciled["results"][0]["status"], "released");
    f = f.reopen();
    let released_get = success(&mut f, "flow", IDS[3], json!({"key":"item"})).await;
    assert_eq!(
        released_get["results"][0]["entry"]["protectFromEviction"],
        false
    );
    let pruned = success(&mut f, "flow", IDS[6], json!({})).await;
    assert_eq!(pruned["stats"]["entryCount"], 1);
    f = f.reopen();
    let after_prune = success(&mut f, "flow", IDS[3], json!({"key":"item"})).await;
    assert_eq!(
        after_prune["results"][0]["entry"]["payload"],
        json!({"value":42})
    );
    let deleted = success(
        &mut f,
        "flow",
        IDS[1],
        json!({"key":"item","expectedRevision":revision}),
    )
    .await;
    assert_eq!(deleted["deletedCount"], 1);
    f = f.reopen();
    let missing = success(&mut f, "flow", IDS[3], json!({"key":"item"})).await;
    assert_eq!(missing["results"][0]["status"], "miss");
}

#[tokio::test]
async fn cache_exchange_conflict_and_reopen() {
    let mut f = fixture();
    let mut input = put_input();
    input["expectedRevision"] = Value::Null;
    let first = success(&mut f, "flow", IDS[2], input.clone()).await;
    assert!(first["revision"].as_str().is_some());
    rejected(&mut f, "flow", IDS[2], input).await;
    f = f.reopen();
    let get = success(&mut f, "flow", IDS[3], json!({"key":"item"})).await;
    assert_eq!(get["results"][0]["entry"]["payload"], json!({"value":42}));
}

#[tokio::test]
async fn cache_ttl_bounds_are_validated() {
    let mut f = fixture();
    let valid = success(&mut f, "flow", IDS[0], json!({"ttlSeconds":31_536_000})).await;
    assert_eq!(valid["stats"]["policy"]["ttlSeconds"], 31_536_000);
    for ttl in [-1, 0, 31_536_001, i64::MAX] {
        rejected(&mut f, "flow", IDS[0], json!({"ttlSeconds":ttl})).await;
    }
}

#[tokio::test]
async fn cache_catalog_denies_disallowed_plugin_without_side_effect() {
    let mut f = CatalogFixture::new()
        .allowed_plugins(&["noko/cache-get"])
        .caller_ceiling(&IDS);
    f.write_workflow("flow", json!({"id":"flow","nodes":[{"id":"n","kind":"plugin","pluginId":"noko/cache-put"}],"steps":[{"id":"step","nodeId":"n"}]}));
    let err = f
        .launch("flow", [("n".into(), put_input())].into())
        .await
        .err()
        .expect("plugin must be rejected");
    assert_eq!(err.code, "INVALID_EXECUTION");
    assert_eq!(err.message, "Workflow failed validation");
    f = f.reopen();
    let get = success(&mut f, "flow", IDS[3], json!({"key":"item"})).await;
    assert_eq!(get["results"][0]["status"], "miss");
}

fn operation_input(id: &str) -> Value {
    match id {
        "noko/cache-put" => put_input(),
        "noko/cache-exchange" => {
            let mut input = put_input();
            input["expectedRevision"] = Value::Null;
            input
        }
        "noko/cache-get" => json!({"key":"item"}),
        "noko/cache-delete" => json!({"entries":[]}),
        "noko/cache-protect" => json!({"entries":[]}),
        "noko/cache-reconcile" => json!({"references":[]}),
        _ => json!({}),
    }
}

async fn reserved_id_is_denied(id: &str) {
    // Both reserved scopes and the ordinary control are explicitly granted. Removing
    // the prefix check therefore admits the reserved input and fails this test.
    for (field, value) in [
        ("cacheId", "x-gateway-test"),
        ("cacheId", "x-plugin-test"),
        ("scope", "x-gateway-test"),
        ("scope", "x-plugin-test"),
    ] {
        let mut f = fixture();
        let mut input = operation_input(id);
        if id == "noko/cache-delete" || id == "noko/cache-protect" {
            let cache_id = if field == "scope" {
                "retrieval-cache"
            } else {
                "normal-cache"
            };
            let mut entry = put_input();
            entry["cacheId"] = json!(cache_id);
            if field == "scope" {
                entry["scope"] = json!("normal-scope");
            }
            let put = success(&mut f, "flow", IDS[7], entry).await;
            let revision = put["results"][0]["entry"]["revision"].as_str().unwrap();
            input["entries"] = if id == "noko/cache-delete" {
                json!([{"key":"item","revision":revision}])
            } else {
                json!([{"key":"item","revision":revision,"protectFromEviction":true}])
            };
        }
        input[field] = json!(value);
        rejected(&mut f, "flow", id, input.clone()).await;
        input[field] = json!(if field == "scope" {
            "normal-scope"
        } else {
            "normal-cache"
        });
        success(&mut f, "flow", id, input).await;
    }
}

macro_rules! reserved_test {
    ($name:ident, $id:literal) => {
        #[tokio::test]
        async fn $name() {
            reserved_id_is_denied($id).await;
        }
    };
}
reserved_test!(reserved_configure, "noko/cache-configure");
reserved_test!(reserved_delete, "noko/cache-delete");
reserved_test!(reserved_exchange, "noko/cache-exchange");
reserved_test!(reserved_get, "noko/cache-get");
reserved_test!(reserved_protect, "noko/cache-protect");
reserved_test!(reserved_prune, "noko/cache-prune");
reserved_test!(reserved_put, "noko/cache-put");
reserved_test!(reserved_reconcile, "noko/cache-reconcile");

#[tokio::test]
async fn reserved_maintain_requires_grant() {
    let mut f = fixture();
    rejected(
        &mut f,
        "flow",
        IDS[4],
        json!({"cacheIds":["x-plugin-test"]}),
    )
    .await;
    let result = success(
        &mut f,
        "flow",
        IDS[4],
        json!({"cacheIds":["x-gateway-test"]}),
    )
    .await;
    assert_eq!(result["status"], "ok");
    assert_eq!(result["skippedCacheCount"], 1);
}

#[tokio::test]
async fn stale_revisions_do_not_delete_or_protect() {
    let mut f = fixture();
    let first = success(&mut f, "flow", IDS[7], put_input()).await;
    let stale = first["results"][0]["entry"]["revision"]
        .as_str()
        .unwrap()
        .to_owned();
    let mut updated = put_input();
    updated["payload"] = json!({"value":43});
    let second = success(&mut f, "flow", IDS[7], updated).await;
    assert_ne!(second["results"][0]["entry"]["revision"], stale);
    rejected(
        &mut f,
        "flow",
        IDS[1],
        json!({"key":"item","expectedRevision":stale}),
    )
    .await;
    rejected(
        &mut f,
        "flow",
        IDS[5],
        json!({"entries":[{"key":"item","revision":stale,"protectFromEviction":true}]}),
    )
    .await;
    f = f.reopen();
    let get = success(&mut f, "flow", IDS[3], json!({"key":"item"})).await;
    assert_eq!(get["results"][0]["entry"]["payload"], json!({"value":43}));
    assert_eq!(get["results"][0]["entry"]["protectFromEviction"], false);
}

#[tokio::test]
async fn maintenance_deletes_expired_entries() {
    let mut f = fixture();
    // Store under the default TTL, then shorten it so scheduling delay cannot
    // make fetchedAt invalid before the put is processed.
    success(&mut f, "flow", IDS[7], put_input()).await;
    success(&mut f, "flow", IDS[0], json!({"ttlSeconds":5})).await;
    tokio::time::sleep(std::time::Duration::from_millis(5200)).await;
    let result = success(
        &mut f,
        "flow",
        IDS[4],
        json!({"cacheIds":["retrieval-cache"]}),
    )
    .await;
    assert_eq!(result["status"], "ok");
    assert_eq!(result["expiredEntryCount"], 1);
    assert_eq!(result["entryCount"], 0);
    f = f.reopen();
    let get = success(&mut f, "flow", IDS[3], json!({"key":"item"})).await;
    assert_eq!(get["results"][0]["status"], "miss");
}

#[tokio::test]
async fn maintenance_is_confined_to_its_owner() {
    let mut f = fixture().principal("owner-a");
    success(&mut f, "flow", IDS[7], put_input()).await;
    f = f.reopen().principal("owner-b");
    let miss = success(&mut f, "flow", IDS[3], json!({"key":"item"})).await;
    let mut other = put_input();
    other["key"] = json!("other-item");
    success(&mut f, "flow", IDS[7], other).await;
    success(&mut f, "flow", IDS[0], json!({"ttlSeconds":5})).await;
    tokio::time::sleep(std::time::Duration::from_millis(5200)).await;
    let result = success(
        &mut f,
        "flow",
        IDS[4],
        json!({"cacheIds":["retrieval-cache"]}),
    )
    .await;
    assert_eq!(result["status"], "ok");
    f = f.reopen().principal("owner-a");
    let get = success(&mut f, "flow", IDS[3], json!({"key":"item"})).await;
    assert_eq!(
        (
            miss["results"][0]["status"].clone(),
            result["expiredEntryCount"].clone(),
            get["results"][0]["entry"]["payload"].clone()
        ),
        (json!("miss"), json!(1), json!({"value":42})),
        "owner B must miss A's key, expire only B's key, and leave A's entry intact"
    );
}
