use std::time::Duration;

use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

use super::{super::tests::LoopbackClient, *};
use crate::graphql_read::Projection;

const TOKEN: &str = "offline-author-memory-fixture";
const USERS: &str = "/2/users";

#[tokio::test]
async fn both_primary_routes_preserve_expansions_and_bind_bounded_optional_user_reads() {
    let valid_batch: Vec<_> = (1000..1100).map(|id| id.to_string()).collect();
    let unrelated_includes = valid_batch
        .iter()
        .skip(1)
        .enumerate()
        .map(|(index, author)| json!({"id": (2000 + index).to_string(), "author_id":author}));
    let mut included_tweets = vec![
        json!({"id":"904","author_id":"1000","attachments":{"media_keys":["media_9"]}}),
        json!({"id":"905","author_id":"9000"}),
    ];
    included_tweets.extend(unrelated_includes);
    let fixture = json!({
        "data":[
            {"id":"901","author_id":"51","referenced_tweets":[{"id":"904","type":"quoted"}]},
            {"id":"902","author_id":"9000"},
            {"id":"903","author_id":"1%2C2"}
        ],
        "includes":{
            "tweets":included_tweets,
            "media":[{"media_key":"media_9","type":"photo","url":"https://example.test/p.png"}]
        }
    });
    for (source, endpoint, name) in [
        (
            r#"searchPosts(query:"invented")"#,
            "/2/tweets/search/recent",
            Value::Null,
        ),
        (r#"posts(ids:["901","902","903"])"#, "/2/tweets", json!(17)),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path(endpoint))
            .and(header("authorization", format!("Bearer {TOKEN}")))
            .and(query_param(
                "tweet.fields",
                "attachments,author_id,referenced_tweets",
            ))
            .and(query_param(
                "expansions",
                "attachments.media_keys,referenced_tweets.id",
            ))
            .respond_with(ResponseTemplate::new(200).set_body_json(&fixture))
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path(USERS))
            .and(header("authorization", format!("Bearer {TOKEN}")))
            .and(query_param("ids", valid_batch.join(",")))
            .and(query_param("user.fields", "id,name,username"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":[
                {"id":"1000","username":"learned_author","name":name},
                {"id":"1001","username":"invalid name"},
                {"id":"1002","username":"invalid_display","name":"x".repeat(513)},
                {"id":"7777","username":"unrequested"}
            ]})))
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path(USERS))
            .and(query_param("ids", "9000"))
            .respond_with(ResponseTemplate::new(429).set_body_json(json!({"type":"fixture"})))
            .expect(1)
            .mount(&server)
            .await;

        let selection = "posts { id author { id username } quote { id author { id username } mediaAvailability { status } } }";
        let document = format!("{{ page: {source} {{ {selection} }} }}");
        let (plan, projection) = Projection::plan(&document, Duration::from_secs(3)).unwrap();
        let executor = ReadExecutor::with_client(
            super::super::ApiOrigin::X,
            LoopbackClient::new(server.uri()),
        );
        let mut memory =
            UserMemory::from_json(r#"[{"id":"51","username":"cached_author"}]"#).unwrap();
        let report = executor
            .execute_read_bearer_with_user_memory(
                &plan,
                &Secret::new(TOKEN.to_owned()),
                &CancellationToken::new(),
                &mut memory,
            )
            .await;
        let ReadOutcome::Page(page) = report.result.unwrap() else {
            panic!("expected posts")
        };
        let output = projection.project(page).unwrap();
        assert_eq!(
            output["data"]["page"]["posts"],
            json!([
                {"id":"901","author":{"id":"51","username":"cached_author"},"quote":{
                    "id":"904","author":{"id":"1000","username":"learned_author"},"mediaAvailability":[{"status":"available"}]
                }},
                {"id":"902","author":null,"quote":null},
                {"id":"903","author":null,"quote":null}
            ])
        );
        let user_memory = report.user_memory.unwrap();
        assert_eq!(
            json!(user_memory.delta),
            json!([{"id":"1000","username":"learned_author"}])
        );
        assert_eq!(user_memory.unavailable_count, 100);
        assert_eq!(
            memory.entries().map(UserMetadata::id).collect::<Vec<_>>(),
            ["1000", "51"]
        );
        assert!(report.failure.is_none());
        let usage = report.resource_usage.unwrap();
        assert_eq!(usage.http_responses, 3);
        assert_eq!(usage.successful_responses, 2);
        assert_eq!(usage.unclassified_resources, 0);
        assert_eq!(
            usage
                .resources
                .iter()
                .filter(|entry| entry.kind == ResourceKind::User)
                .count(),
            4
        );
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 3);
        assert!(
            !requests[0]
                .url
                .query_pairs()
                .any(|(key, _)| key == "user.fields")
        );
        server.verify().await;
    }
}

#[tokio::test]
async fn optional_author_lookup_uses_the_remainder_of_the_primary_deadline() {
    let server = MockServer::start().await;
    Mock::given(path("/2/tweets"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(json!({"data":[
                    {"id":"901","author_id":"51"}
                ]}))
                .set_delay(Duration::from_millis(300)),
        )
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(path(USERS))
        .and(query_param("ids", "51"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(json!({"data":[
                    {"id":"51","username":"arrived_too_late"}
                ]}))
                .set_delay(Duration::from_millis(300)),
        )
        .expect(1)
        .mount(&server)
        .await;
    let document = r#"{ posts(ids:["901"]) { posts { id author { id } } } }"#;
    let (plan, projection) = Projection::plan(document, Duration::from_millis(500)).unwrap();
    let executor = ReadExecutor::with_client(
        super::super::ApiOrigin::X,
        LoopbackClient::new(server.uri()),
    );
    let mut memory = UserMemory::from_json("[]").unwrap();
    let report = executor
        .execute_read_bearer_with_user_memory(
            &plan,
            &Secret::new(TOKEN.to_owned()),
            &CancellationToken::new(),
            &mut memory,
        )
        .await;
    let ReadOutcome::Page(page) = report.result.unwrap() else {
        panic!("expected post")
    };
    assert_eq!(
        projection.project(page).unwrap()["data"]["posts"]["posts"],
        json!([{"id":"901","author":null}])
    );
    assert!(report.failure.is_none());
    let usage = report.resource_usage.unwrap();
    assert_eq!(usage.http_responses, 1);
    assert_eq!(usage.successful_responses, 1);
    assert_eq!(usage.unclassified_resources, 1);
    let user_memory = report.user_memory.unwrap();
    assert_eq!(user_memory.unavailable_count, 1);
    assert!(user_memory.delta.is_empty());
    assert!(memory.get("51").is_none());
    server.verify().await;
}

#[tokio::test]
async fn declined_primary_and_id_only_read_never_dispatch_author_lookup() {
    for (source, status, response) in [
        (
            r#"{ posts(ids:["901"]) { posts { author { id } } } }"#,
            429,
            json!({"data":[{"id":"901","author_id":"51"}]}),
        ),
        (
            r#"{ posts(ids:["901"]) { posts { author { id } } } }"#,
            200,
            json!({"data":[{"author_id":"51"}]}),
        ),
        (
            r#"{ posts(ids:["901"]) { posts { id } } }"#,
            200,
            json!({"data":[{"id":"901","author_id":"51"}]}),
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(path("/2/tweets"))
            .respond_with(ResponseTemplate::new(status).set_body_json(response))
            .expect(1)
            .mount(&server)
            .await;
        let (plan, _) = Projection::plan(source, Duration::from_secs(2)).unwrap();
        let executor = ReadExecutor::with_client(
            super::super::ApiOrigin::X,
            LoopbackClient::new(server.uri()),
        );
        let mut memory = UserMemory::from_json("[]").unwrap();
        let report = executor
            .execute_read_bearer_with_user_memory(
                &plan,
                &Secret::new(TOKEN.to_owned()),
                &CancellationToken::new(),
                &mut memory,
            )
            .await;
        match report.failure {
            Some(failure) => {
                assert_eq!(failure.request_attempts, 1);
                assert!(report.result.is_err());
                assert!(report.user_memory.is_none());
            }
            None => {
                assert!(report.result.is_ok());
                let report = report.user_memory.unwrap();
                assert_eq!(report.unavailable_count, 0);
                assert!(report.delta.is_empty());
            }
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
        assert_eq!(memory.entries().len(), 0);
    }
}
