use noko_plugin_wrike_core::{Executor, HttpExecutor, Secret, Tier, executor::ExecutorError};
use serde_json::{Value, json};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

fn executor(server: &MockServer, tier: Tier) -> HttpExecutor {
    HttpExecutor::new_for_test(
        url::Url::parse(&server.uri()).unwrap(),
        Secret::new("synthetic-token".into()),
        tier,
    )
    .unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn lower_tiers_reject_every_higher_tier_operation_without_http() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(500))
        .expect(0)
        .mount(&server)
        .await;
    Mock::given(method("PUT"))
        .respond_with(ResponseTemplate::new(500))
        .expect(0)
        .mount(&server)
        .await;
    Mock::given(method("DELETE"))
        .respond_with(ResponseTemplate::new(500))
        .expect(0)
        .mount(&server)
        .await;
    let admin: Vec<Value> = serde_json::from_str(include_str!("../src/definitions.json")).unwrap();
    let writer: Vec<Value> =
        serde_json::from_str(include_str!("../../write/src/definitions.json")).unwrap();
    assert_eq!(admin.len(), 9);
    assert_eq!(writer.len(), 27);
    for tier in [Tier::Reader, Tier::Writer] {
        let executor = executor(&server, tier);
        for operation in &admin {
            let id = operation["id"].as_str().unwrap();
            assert!(
                matches!(
                    executor.execute(id, json!({})),
                    Err(ExecutorError::Unsupported)
                ),
                "{tier:?}: {id}"
            );
        }
    }
    let reader = executor(&server, Tier::Reader);
    for operation in &writer {
        let id = operation["id"].as_str().unwrap();
        assert!(
            matches!(
                reader.execute(id, json!({})),
                Err(ExecutorError::Unsupported)
            ),
            "{id}"
        );
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn admin_can_execute_writer_mutation() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/api/v4/folders/fixture/tasks"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(json!({"data": [{"id": "fixture"}]})),
        )
        .expect(1)
        .mount(&server)
        .await;
    assert!(
        executor(&server, Tier::Admin)
            .execute(
                "tasks.create",
                json!({"input": {"folderId": "fixture", "title": "fixture"}})
            )
            .is_ok()
    );
}
