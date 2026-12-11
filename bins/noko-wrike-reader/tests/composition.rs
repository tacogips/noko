#![forbid(unsafe_code)]

#[path = "../src/main.rs"]
#[allow(dead_code)]
mod bin;

use noko_plugin_wrike_core::{HttpExecutor, Secret, Tier};
use noko_tool_kit::EnvMap;
use std::sync::Arc;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

#[tokio::test]
async fn tier_query_uses_mock_service() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/api/v4/tasks/fixture"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(
            r#"{"data":[{"id":"fixture","title":"Example"}]}"#,
            "application/json",
        ))
        .expect(1)
        .mount(&server)
        .await;
    let executor = HttpExecutor::new_for_test(
        server.uri().parse().unwrap(),
        Secret::new("synthetic-token".into()),
        Tier::Reader,
    )
    .unwrap();
    let resolvers = bin::resolvers(Arc::new(executor)).unwrap();
    let code = tokio::task::spawn_blocking(move || {
        let mut metadata = Vec::new();
        metadata.extend(noko_plugin_wrike_read::metadata().unwrap());
        let args = vec![
            "graphql".into(),
            "query".into(),
            r#"{ task(id: "fixture") { id title } }"#.into(),
        ];
        noko_plugin_wrike_cli::run_with(
            "reader",
            &args,
            &metadata,
            include_str!("../src/schema.graphql"),
            &resolvers,
            &EnvMap::new(),
        )
    })
    .await
    .unwrap();
    assert_eq!(code, 0);
}

#[tokio::test]
async fn reader_denies_admin_mutation_before_request() {
    let server = MockServer::start().await;
    let executor = HttpExecutor::new_for_test(
        server.uri().parse().unwrap(),
        Secret::new("synthetic-token".into()),
        Tier::Reader,
    )
    .unwrap();
    let resolvers = bin::resolvers(Arc::new(executor)).unwrap();
    let code = tokio::task::spawn_blocking(move || {
        let metadata = noko_plugin_wrike_read::metadata().unwrap();
        let args = vec![
            "graphql".into(),
            "query".into(),
            r#"mutation { deleteTask(input: { taskId: "fixture" }) { deletedId } }"#.into(),
        ];
        noko_plugin_wrike_cli::run_with(
            "reader",
            &args,
            &metadata,
            include_str!("../src/schema.graphql"),
            &resolvers,
            &EnvMap::new(),
        )
    })
    .await
    .unwrap();
    assert_ne!(code, 0);
    assert!(server.received_requests().await.unwrap().is_empty());
}
