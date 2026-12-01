#![cfg(unix)]
#[path = "support/catalog_fixture.rs"]
mod catalog_fixture;
use catalog_fixture::CatalogFixture;
use serde_json::json;

#[tokio::test]
async fn catalog_kv_round_trip_survives_reopen() {
    let mut fixture = CatalogFixture::new();
    fixture.write_workflow("fixture", json!({"id":"fixture", "nodes":[{"id":"set","kind":"plugin","pluginId":"noko/kv-set"},{"id":"get","kind":"plugin","pluginId":"noko/kv-get"}], "steps":[{"id":"set","nodeId":"set"},{"id":"get","nodeId":"get"}], "transitions":[{"fromStepId":"set","target":{"kind":"local","toStepId":"get"}}]}));
    let result = fixture
        .launch(
            "fixture",
            [
                ("set".into(), json!({"key":"key","value":{"answer":42}})),
                ("get".into(), json!({"key":"key"})),
            ]
            .into(),
        )
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    assert_eq!(fixture.outputs("get")[0]["value"], json!({"answer":42}));
    fixture = fixture.reopen();
    assert_eq!(fixture.outputs("get")[0]["value"], json!({"answer":42}));
    fixture.write_workflow("fixture", json!({"id":"fixture", "nodes":[{"id":"get","kind":"plugin","pluginId":"noko/kv-get"}], "steps":[{"id":"get","nodeId":"get"}]}));
    let result = fixture
        .launch("fixture", [("get".into(), json!({"key":"key"}))].into())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    assert_eq!(fixture.outputs("get")[0]["value"], json!({"answer":42}));
}

#[tokio::test]
async fn catalog_grant_denies_set_without_persisting() {
    let mut fixture = CatalogFixture::new().allowed_plugins(&["noko/kv-get"]);
    fixture.write_workflow("fixture", json!({"id":"fixture", "nodes":[{"id":"set","kind":"plugin","pluginId":"noko/kv-set"}], "steps":[{"id":"set","nodeId":"set"}]}));
    assert!(
        fixture
            .launch(
                "fixture",
                [("set".into(), json!({"key":"key","value":42}))].into()
            )
            .await
            .is_err()
    );
    fixture = fixture.reopen();
    fixture.write_workflow("fixture", json!({"id":"fixture", "nodes":[{"id":"get","kind":"plugin","pluginId":"noko/kv-get"}], "steps":[{"id":"get","nodeId":"get"}]}));
    let result = fixture
        .launch("fixture", [("get".into(), json!({"key":"key"}))].into())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    assert_eq!(fixture.outputs("get")[0]["found"], false);
}

#[tokio::test]
async fn both_principals_persist_sessions_on_shared_host() {
    let mut fixture = CatalogFixture::new().principal("owner-a");
    fixture.write_workflow("fixture", json!({"id":"fixture","nodes":[{"id":"set","kind":"plugin","pluginId":"noko/kv-set"},{"id":"get","kind":"plugin","pluginId":"noko/kv-get"}],"steps":[{"id":"set","nodeId":"set"},{"id":"get","nodeId":"get"}],"transitions":[{"fromStepId":"set","target":{"kind":"local","toStepId":"get"}}]}));
    let result = fixture
        .launch(
            "fixture",
            [
                ("set".into(), json!({"key":"key","value":42})),
                ("get".into(), json!({"key":"key"})),
            ]
            .into(),
        )
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    assert_eq!(fixture.outputs("get")[0]["value"], 42);
    fixture = fixture.reopen().principal("owner-b");
    fixture.write_workflow("fixture", json!({"id":"fixture","nodes":[{"id":"get","kind":"plugin","pluginId":"noko/kv-get"}],"steps":[{"id":"get","nodeId":"get"}]}));
    let result = fixture
        .launch("fixture", [("get".into(), json!({"key":"key"}))].into())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    assert_eq!(fixture.outputs("get")[0]["found"], false);
    fixture = fixture.reopen().principal("owner-a");
    let result = fixture
        .launch("fixture", [("get".into(), json!({"key":"key"}))].into())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    assert_eq!(fixture.outputs("get")[0]["value"], 42);
    let sessions: i64 = fixture
        .store
        .transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT count(*) FROM workflow_runtime_snapshots",
                    [],
                    |row| row.get(0),
                )
                .map_err(|error| noko_session::StoreError::Backend(error.to_string()))
        })
        .unwrap();
    assert_eq!(sessions, 3);
}
