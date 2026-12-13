use super::*;

#[tokio::test]
async fn kv_delete_and_list_reject_forged_host_fields() {
    for id in ["noko/kv-delete", "noko/kv-list"] {
        for field in ["scope", "owner", "storeId", "kvRoot"] {
            for in_config in [false, true] {
                let mut f = CatalogFixture::new().allowed_plugins(&[
                    "noko/kv-set",
                    "noko/kv-get",
                    "noko/kv-delete",
                    "noko/kv-list",
                ]);
                run(
                    &mut f,
                    "fixture",
                    "noko/kv-set",
                    json!({}),
                    json!({"key":"a","value":42}),
                )
                .await;
                let seeded = run(
                    &mut f,
                    "other",
                    "noko/kv-set",
                    json!({}),
                    json!({"key":"a","value":99}),
                )
                .await;
                assert_eq!(seeded["entry"]["value"], 99);
                let mut config = json!({});
                let mut input = json!({"key":"a"});
                if in_config {
                    config[field] = json!("other");
                } else {
                    input[field] = json!("other");
                }
                workflow(&f, "fixture", id, config);
                let expected = "invalid or unauthorized KV operation";
                let error = match f.launch("fixture", [("n".into(), input)].into()).await {
                    Err(error) => error,
                    Ok(_) => panic!("{id} accepted forged {field} (config={in_config})"),
                };
                assert_eq!(error.code, "EXECUTION_FAILED");
                assert_eq!(error.message, "Workflow execution failed");
                assert!(
                    f.last_session_failure_reasons()
                        .iter()
                        .any(|reason| reason.contains(expected)),
                    "{id} {field} config={in_config}"
                );
                f = f.reopen();
                let value = run(
                    &mut f,
                    "fixture",
                    "noko/kv-get",
                    json!({}),
                    json!({"key":"a"}),
                )
                .await;
                assert_eq!(value["found"], true);
                assert_eq!(value["value"], 42);
                let foreign = run(
                    &mut f,
                    "other",
                    "noko/kv-get",
                    json!({}),
                    json!({"key":"a"}),
                )
                .await;
                assert_eq!(foreign["found"], true);
                assert_eq!(foreign["value"], 99);
            }
        }
    }
}

#[tokio::test]
async fn kv_delete_catalog_survives_reopen_and_isolates_workflow() {
    let mut f =
        CatalogFixture::new().allowed_plugins(&["noko/kv-set", "noko/kv-get", "noko/kv-delete"]);
    run(
        &mut f,
        "fixture",
        "noko/kv-set",
        json!({}),
        json!({"key":"a","value":42}),
    )
    .await;
    let foreign = run(
        &mut f,
        "other",
        "noko/kv-delete",
        json!({}),
        json!({"key":"a"}),
    )
    .await;
    assert_eq!(
        foreign,
        json!({"status":"ok","operation":"delete","scope":"other","deleted":false,"key":"a"})
    );
    let original = run(
        &mut f,
        "fixture",
        "noko/kv-get",
        json!({}),
        json!({"key":"a"}),
    )
    .await;
    assert_eq!(original["value"], json!(42));
    let out = run(
        &mut f,
        "fixture",
        "noko/kv-delete",
        json!({}),
        json!({"key":"a"}),
    )
    .await;
    assert_eq!(
        out,
        json!({"status":"ok","operation":"delete","scope":"fixture","deleted":true,"key":"a"})
    );
    f = f.reopen();
    let out = run(
        &mut f,
        "fixture",
        "noko/kv-get",
        json!({}),
        json!({"key":"a"}),
    )
    .await;
    assert_eq!(
        out,
        json!({"status":"ok","operation":"get","scope":"fixture","found":false,"key":"a","value":null})
    );
    let out = run(
        &mut f,
        "other",
        "noko/kv-delete",
        json!({}),
        json!({"key":"a"}),
    )
    .await;
    assert_eq!(
        out,
        json!({"status":"ok","operation":"delete","scope":"other","deleted":false,"key":"a"})
    );
}

#[tokio::test]
async fn kv_list_catalog_survives_reopen_and_isolates_workflow() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/kv-set", "noko/kv-list"]);
    let saved = run(
        &mut f,
        "fixture",
        "noko/kv-set",
        json!({}),
        json!({"key":"a","value":42}),
    )
    .await;
    let entry = saved["entry"].clone();
    assert_eq!(entry["scope"], "fixture");
    assert_eq!(entry["key"], "a");
    assert_eq!(entry["value"], 42);
    assert!(entry["createdAt"].as_str().is_some_and(|s| !s.is_empty()));
    assert_eq!(entry["createdAt"], entry["updatedAt"]);
    f = f.reopen();
    let out = run(
        &mut f,
        "fixture",
        "noko/kv-list",
        json!({}),
        json!({"keyPrefix":"a","limit":3}),
    )
    .await;
    assert_eq!(
        out,
        json!({"status":"ok","operation":"list","scope":"fixture","count":1,"entries":[entry],"keys":["a"],"limit":3,"offset":0})
    );
    let other = run(
        &mut f,
        "other",
        "noko/kv-list",
        json!({}),
        json!({"limit":3}),
    )
    .await;
    assert_eq!(
        other,
        json!({"status":"ok","operation":"list","scope":"other","count":0,"entries":[],"keys":[],"limit":3,"offset":0})
    );
}

#[tokio::test]
async fn page_state_catalog_survives_reopen_and_isolates_workflow() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/page-state"]);
    let out = run(
        &mut f,
        "fixture",
        "noko/page-state",
        json!({"action":"update","pageId":"p","expectedRevision":0,"state":{"count":1}}),
        json!({}),
    )
    .await;
    assert_eq!(out, json!({"pageId":"p","revision":1,"state":{"count":1}}));
    f = f.reopen();
    let out = run(
        &mut f,
        "fixture",
        "noko/page-state",
        json!({"action":"load","pageId":"p"}),
        json!({}),
    )
    .await;
    assert_eq!(out, json!({"pageId":"p","revision":1,"state":{"count":1}}));
    let out = run(
        &mut f,
        "other",
        "noko/page-state",
        json!({"action":"load","pageId":"p"}),
        json!({}),
    )
    .await;
    assert_eq!(out, json!({"pageId":"p","revision":0,"state":{}}));
    let out = run(
        &mut f,
        "other",
        "noko/page-state",
        json!({"action":"update","pageId":"p","expectedRevision":0,"state":{"count":99}}),
        json!({}),
    )
    .await;
    assert_eq!(out, json!({"pageId":"p","revision":1,"state":{"count":99}}));
    let out = run(
        &mut f,
        "fixture",
        "noko/page-state",
        json!({"action":"load","pageId":"p"}),
        json!({}),
    )
    .await;
    assert_eq!(out, json!({"pageId":"p","revision":1,"state":{"count":1}}));
}

#[tokio::test]
async fn kv_denial_precedes_side_effect() {
    for id in ["noko/kv-delete", "noko/kv-list", "noko/page-state"] {
        let mut f = CatalogFixture::new().allowed_plugins(&["noko/kv-set", "noko/kv-get"]);
        run(
            &mut f,
            "fixture",
            "noko/kv-set",
            json!({}),
            json!({"key":"a","value":42}),
        )
        .await;
        let config = if id == "noko/page-state" {
            json!({"action":"update","pageId":"p","expectedRevision":0,"state":{"x":1}})
        } else {
            json!({})
        };
        workflow(&f, "fixture", id, config.clone());
        let before = row_counts(&f);
        let error = match f
            .launch("fixture", [("n".into(), json!({"key":"a"}))].into())
            .await
        {
            Ok(_) => panic!("unexpected admission"),
            Err(error) => error,
        };
        assert_eq!(error.code, "INVALID_EXECUTION");
        assert_eq!(error.message, "Workflow failed validation");
        assert_eq!(
            row_counts(&f),
            before,
            "{id} persisted a session or execution"
        );
        f = f.reopen();
        let value = run(
            &mut f,
            "fixture",
            "noko/kv-get",
            json!({}),
            json!({"key":"a"}),
        )
        .await;
        assert_eq!(value["value"], json!(42));
        f = f.allowed_plugins(&["noko/kv-set", "noko/kv-get", id]);
        let control = run(&mut f, "fixture", id, config, json!({"key":"a"})).await;
        match id {
            "noko/kv-delete" => assert_eq!(control["deleted"], true),
            "noko/kv-list" => assert_eq!(control["count"], 1),
            "noko/page-state" => assert_eq!(control["revision"], 1),
            _ => unreachable!(),
        }
    }
}

#[tokio::test]
async fn page_state_stale_revision_and_forged_scope_are_rejected() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/page-state"]);
    run(
        &mut f,
        "fixture",
        "noko/page-state",
        json!({"action":"update","pageId":"p","expectedRevision":0,"state":{"x":1}}),
        json!({}),
    )
    .await;
    let seeded = run(
        &mut f,
        "other",
        "noko/page-state",
        json!({"action":"update","pageId":"p","expectedRevision":0,"state":{"x":99}}),
        json!({}),
    )
    .await;
    assert_eq!(seeded["state"], json!({"x":99}));
    for (config, expected) in [
        (
            json!({"action":"update","pageId":"p","expectedRevision":0,"state":{"x":2}}),
            "page state revision conflict; reload before continuing",
        ),
        (
            json!({"action":"load","pageId":"p","scope":"other"}),
            "invalid or unauthorized page state operation",
        ),
        (
            json!({"action":"load","pageId":"p","owner":"other"}),
            "invalid or unauthorized page state operation",
        ),
    ] {
        workflow(&f, "fixture", "noko/page-state", config);
        let error = match f.launch("fixture", Default::default()).await {
            Ok(_) => panic!("unexpected success"),
            Err(error) => error,
        };
        assert_eq!(error.code, "EXECUTION_FAILED");
        assert_eq!(error.message, "Workflow execution failed");
        assert!(
            f.last_session_failure_reasons()
                .iter()
                .any(|reason| reason.contains(expected)),
            "missing persisted error: {expected}"
        );
    }
    f = f.reopen();
    let out = run(
        &mut f,
        "fixture",
        "noko/page-state",
        json!({"action":"load","pageId":"p"}),
        json!({}),
    )
    .await;
    assert_eq!(out, json!({"pageId":"p","revision":1,"state":{"x":1}}));
    let other = run(
        &mut f,
        "other",
        "noko/page-state",
        json!({"action":"load","pageId":"p"}),
        json!({}),
    )
    .await;
    assert_eq!(other, json!({"pageId":"p","revision":1,"state":{"x":99}}));
}

#[tokio::test]
async fn page_state_excluded_update_preserves_persisted_state() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/page-state"]);
    run(
        &mut f,
        "fixture",
        "noko/page-state",
        json!({"action":"update","pageId":"p","expectedRevision":0,"state":{"x":1}}),
        json!({}),
    )
    .await;
    f = f.allowed_plugins(&["noko/kv-get"]);
    workflow(
        &f,
        "fixture",
        "noko/page-state",
        json!({"action":"update","pageId":"p","expectedRevision":1,"state":{"x":2}}),
    );
    let before = row_counts(&f);
    let error = match f.launch("fixture", Default::default()).await {
        Ok(_) => panic!("unexpected admission"),
        Err(error) => error,
    };
    assert_eq!(error.code, "INVALID_EXECUTION");
    assert_eq!(error.message, "Workflow failed validation");
    assert_eq!(row_counts(&f), before);
    f = f.reopen().allowed_plugins(&["noko/page-state"]);
    let out = run(
        &mut f,
        "fixture",
        "noko/page-state",
        json!({"action":"load","pageId":"p"}),
        json!({}),
    )
    .await;
    assert_eq!(out, json!({"pageId":"p","revision":1,"state":{"x":1}}));
}

#[tokio::test]
async fn kv_is_isolated_by_authenticated_owner() {
    let mut f = CatalogFixture::new()
        .allowed_plugins(&["noko/kv-set", "noko/kv-get"])
        .principal("owner-a");
    run(
        &mut f,
        "fixture",
        "noko/kv-set",
        json!({}),
        json!({"key":"owner-key","value":42}),
    )
    .await;
    f = f.reopen().principal("owner-b");
    let other = run(
        &mut f,
        "fixture",
        "noko/kv-get",
        json!({}),
        json!({"key":"owner-key"}),
    )
    .await;
    assert_eq!(other["found"], false);
    f = f.reopen().principal("owner-a");
    let original = run(
        &mut f,
        "fixture",
        "noko/kv-get",
        json!({}),
        json!({"key":"owner-key"}),
    )
    .await;
    assert_eq!(original["value"], 42);
}

#[tokio::test]
async fn legacy_shared_kv_and_cache_are_not_served() {
    use noko_memory::cache::{CachePut, CacheStore};
    use noko_memory::kvstore::KvStore;

    let mut f = CatalogFixture::new().allowed_plugins(&["noko/kv-get", "noko/cache-get"]);
    KvStore::new(&f.root, "state")
        .unwrap()
        .set("fixture", "legacy", &json!(42), "2026-01-01T00:00:00Z")
        .unwrap();
    let now = chrono::Utc::now();
    CacheStore::new(&f.root)
        .put(
            "retrieval-cache",
            "fixture",
            &[CachePut {
                key: "legacy".into(),
                fetched_at: now.to_rfc3339(),
                payload: json!(42),
                protect_from_eviction: false,
            }],
            now.timestamp_millis(),
        )
        .unwrap();
    let kv = run(
        &mut f,
        "fixture",
        "noko/kv-get",
        json!({}),
        json!({"key":"legacy"}),
    )
    .await;
    assert_eq!(kv["found"], false);
    let cache = run(
        &mut f,
        "fixture",
        "noko/cache-get",
        json!({}),
        json!({"key":"legacy"}),
    )
    .await;
    assert_eq!(cache["results"][0]["status"], "miss");
}
