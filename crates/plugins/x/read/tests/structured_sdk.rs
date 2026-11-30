//! Structured SDK admission, provider request, and selected output contracts.

use std::{future::Future, pin::Pin, sync::Arc, time::Duration};

use bytes::Bytes;
use http::{Request, header::AUTHORIZATION};
use hyper::body::Incoming;
use noko_httpx::{HttpDoer, HttpxClient, HttpxError};
use noko_plugin_x_core::env::Secret;
use noko_plugin_x_read::{
    graphql_read::Projection,
    recent_search::execute::{
        ApiOrigin, ReadExecutor, ReadOutcome, RecentSearchError, ResourceKind,
    },
    sdk_reader::{
        PlannedRead, ProviderFailure, ReadPlan, plan_post_lookup, plan_read, plan_recent_search,
    },
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

const TIMEOUT: Duration = Duration::from_secs(3);
const REMAINING: Duration = Duration::from_secs(2);

struct Loopback {
    origin: String,
    http: HttpxClient,
}

impl HttpDoer for Loopback {
    fn execute<'a>(
        &'a self,
        mut request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<http::Response<Incoming>, HttpxError>> + Send + 'a>>
    {
        assert_eq!(request.uri().scheme_str(), Some("https"));
        assert_eq!(request.uri().host(), Some("api.x.com"));
        assert!(request.headers()[AUTHORIZATION].is_sensitive());
        let target = request.uri().path_and_query().unwrap();
        *request.uri_mut() = format!("{}{target}", self.origin).parse().unwrap();
        self.http.execute(request, cancel)
    }
}

#[tokio::test]
async fn both_sdk_forms_shape_each_route_and_project_the_selected_result() {
    let cases = [
        (
            json!({
                "operation": "searchPosts",
                "arguments": {"query":r#"invented " }) { queryAttack #"#},
                "select": {"posts":{"id":true,"author":{"username":true}}, "pageInfo":{"nextToken":true}},
                "providerFailure":"output"
            }),
            "/2/tweets/search/recent",
            "query",
            r#"invented " }) { queryAttack #"#,
            "author_id",
            "author_id",
            json!({
                "data":{"searchPosts":{
                    "pageInfo":{"nextToken":"opaque+/="},
                    "posts":[{"id":"901","author":{"username":"invented_author"}}]
                }}
            }),
        ),
        (
            json!({
                "queryTemplate":r#"query Fixture { feed: searchPosts(query:"legacy", nextToken:null) {
                    posts { postId:id author { screenName:username } } pageInfo { nextToken }
                } }"#,
                "providerFailure":"output"
            }),
            "/2/tweets/search/recent",
            "query",
            "legacy",
            "author_id",
            "author_id",
            json!({
                "data":{"feed":{
                    "pageInfo":{"nextToken":"opaque+/="},
                    "posts":[{"postId":"901","author":{"screenName":"invented_author"}}]
                }}
            }),
        ),
        (
            json!({
                "queryTemplate":r#"{ batch: posts(ids:["901","904"]) {
                    posts { postId:id quote { author { username } } }
                    availability:lookupAvailability { status }
                } }"#,
                "providerFailure":"output"
            }),
            "/2/tweets",
            "ids",
            "901,904",
            "author_id,referenced_tweets",
            "author_id,referenced_tweets.id",
            json!({
                "data":{"batch":{
                    "availability":[{"status":"available"},{"status":"unknown"}],
                    "posts":[{"postId":"901","quote":{"author":{"username":"invented_author"}}}]
                }}
            }),
        ),
        (
            json!({
                "operation": "posts",
                "arguments": {"ids":["901","904","901"]},
                "selection": ["posts.quote.author.username","posts.id","posts.id",
                              "lookupAvailability.status","lookupAvailability.postId"],
                "providerFailure":"output"
            }),
            "/2/tweets",
            "ids",
            "901,904",
            "author_id,referenced_tweets",
            "author_id,referenced_tweets.id",
            json!({
                "data":{"posts":{
                    "lookupAvailability":[{"postId":"901","status":"available"},{"postId":"904","status":"unknown"}],
                    "posts":[{"id":"901","quote":{"author":{"username":"invented_author"}}}]
                }}
            }),
        ),
    ];
    for (config, endpoint, parameter, value, fields, expansions, expected) in cases {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path(endpoint))
            .and(header(
                "authorization",
                "Bearer synthetic-structured-fixture",
            ))
            .and(query_param(parameter, value))
            .and(query_param("tweet.fields", fields))
            .and(query_param("expansions", expansions))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({
                "data":[{"id":"901","author_id":"501","text":"not selected",
                    "referenced_tweets":[{"id":"902","type":"quoted"}]
                }],
                "includes":{
                    "users":[{"id":"501","username":"invented_author","name":"Synthetic name"}],
                    "tweets":[{"id":"902","author_id":"501"}]
                },
                "meta":{"next_token":"opaque+/="}
            })))
            .expect(1)
            .mount(&server)
            .await;
        let PlannedRead { plan, projection } =
            plan_read(&config, TIMEOUT, REMAINING).unwrap().unwrap();
        let policy = match &plan {
            ReadPlan::RecentSearch(plan) => {
                assert_eq!(
                    *plan,
                    plan_recent_search(&config, TIMEOUT, REMAINING)
                        .unwrap()
                        .unwrap()
                );
                plan.policy
            }
            ReadPlan::AccountMe(_) | ReadPlan::FollowingTimeline(_) => {
                panic!("expected search or exact lookup")
            }
            ReadPlan::PostLookup(plan) => {
                assert_eq!(
                    *plan,
                    plan_post_lookup(&config, TIMEOUT, REMAINING)
                        .unwrap()
                        .unwrap()
                );
                plan.policy
            }
        };
        assert_eq!(policy.timeout, REMAINING);
        assert_eq!(policy.retries, 0);
        assert_eq!(policy.provider_failure, ProviderFailure::Output);
        let executor = ReadExecutor::with_client(
            ApiOrigin::X,
            Arc::new(Loopback {
                origin: server.uri(),
                http: HttpxClient::default(),
            }),
        );
        let ReadOutcome::Page(page) = executor
            .execute_read_bearer(
                &plan,
                &Secret::new("synthetic-structured-fixture".to_owned()),
                &CancellationToken::new(),
            )
            .await
            .unwrap()
        else {
            panic!("expected a structured SDK page");
        };
        assert_eq!(projection.unwrap().project(page).unwrap(), expected);
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 1);
        if value == "legacy" {
            assert!(
                !requests[0]
                    .url
                    .query_pairs()
                    .any(|(key, _)| key == "next_token")
            );
        }
    }
}

#[test]
fn structured_sdk_rejects_ambiguous_or_invalid_fields_before_planning_transport() {
    for extra in [
        json!({"operation":"searchPosts { id }","select":{"posts":{"id":true}}}),
        json!({"select":{"posts":{"id":true}},"selection":["posts.id"]}),
        json!({"queryTemplate":"{ searchPosts(query:\"x\") { posts { id } } }"}),
        json!({"variablesTemplate":"{}"}),
        json!({"nowVariables":{}}),
        json!({"select":null}),
        json!({"select":[]}),
        json!({"select":{}}),
        json!({"select":{"posts":{}}}),
        json!({"select":{"posts":{"id":false}}}),
        json!({"select":{"posts":{"id":"executable"}}}),
        json!({"select":{"posts":{"id @skip(if:true)":true}}}),
        json!({"select":{"posts":{"__typename":true}}}),
        json!({"select":{"posts":{"author":true}}}),
        json!({"select":{"posts":{"id":{"text":true}}}}),
        json!({"selection":["lookupAvailability.status"]}),
        json!({"selection":null}),
        json!({"selection":["posts..id"]}),
        json!({"selection":["posts.id", "posts.id.extra"]}),
        json!({"selection":["posts.id.extra", "posts.id"]}),
        json!({"selection":["posts.quote.quote.quote.id"]}),
        json!({"selection":["field.".repeat(17)]}),
        json!({"selection":vec!["posts.id";257]}),
    ] {
        let mut config = json!({"operation":"searchPosts","arguments":{"query":"invented"}});
        config
            .as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        assert!(plan_read(&config, TIMEOUT, REMAINING).is_err(), "{config}");
        assert!(
            plan_recent_search(&config, TIMEOUT, REMAINING).is_err(),
            "{config}"
        );
    }
    assert!(plan_post_lookup(
        &json!({"operation":"posts","arguments":{"ids":["901"]},"select":{"posts":{"replies":true}}}),
        TIMEOUT,
        REMAINING,
    ).is_err());
}

#[test]
fn no_selection_preserves_old_sdk_plans() {
    for (config, expected) in [
        (
            json!({"operation":"searchPosts","arguments":{"query":"invented"}}),
            "/2/tweets/search/recent?query=invented&max_results=10",
        ),
        (
            json!({"operation":"posts","arguments":{"ids":["901"]}}),
            "/2/tweets?ids=901",
        ),
    ] {
        let PlannedRead { plan, projection } =
            plan_read(&config, TIMEOUT, REMAINING).unwrap().unwrap();
        assert!(projection.is_none());
        let target = match plan {
            ReadPlan::RecentSearch(plan) => plan.request.request_target(),
            ReadPlan::PostLookup(plan) => plan.request.request_target(),
            ReadPlan::AccountMe(_) | ReadPlan::FollowingTimeline(_) => {
                panic!("expected search or exact lookup")
            }
        };
        assert_eq!(target, expected);
    }
    assert!(
        plan_read(
            &json!({"operation":"unimplemented","arguments":Value::Null}),
            TIMEOUT,
            REMAINING
        )
        .unwrap()
        .is_none()
    );
}

#[test]
fn combined_sdk_admits_legacy_cursors_but_rejects_unavailable_fields() {
    let invalid = json!({
        "queryTemplate":r#"{ searchPosts(query:"legacy", nextToken:null) { posts { unsupportedField } } }"#
    });
    assert!(plan_read(&invalid, TIMEOUT, REMAINING).is_err());
    assert!(
        plan_recent_search(&invalid, TIMEOUT, REMAINING)
            .unwrap()
            .is_some()
    );

    for (literal, wire) in [
        ("null", None),
        (r#""null""#, Some("null")),
        (r#""opaque+/=""#, Some("opaque+/=")),
    ] {
        let config = json!({"queryTemplate":format!(r#"{{ searchPosts(query:"legacy", nextToken:{literal}) {{ pageInfo {{ nextToken }} }} }}"#)});
        let PlannedRead { plan, projection } =
            plan_read(&config, TIMEOUT, REMAINING).unwrap().unwrap();
        assert!(projection.is_some());
        let ReadPlan::RecentSearch(plan) = plan else {
            panic!("expected recent search")
        };
        let parameters = plan.request.query_parameters();
        let cursor = parameters
            .iter()
            .find(|(key, _)| *key == "next_token")
            .map(|(_, value)| value.as_ref());
        assert_eq!(cursor, wire);
    }
}

#[tokio::test]
async fn account_me_uses_one_authenticated_user_read_per_supported_entry() {
    use noko_clock::SystemClock;
    use noko_plugin_x_core::memory::UserMemory;
    use noko_plugin_x_read::author_cache::execute_cached_read;

    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/2/users/me"))
        .and(header("authorization", "Bearer synthetic-user-context"))
        .and(query_param("user.fields", "id,name,username"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data":{"id":"901","username":"kite_profile","name":"Invented Name",
                "description":"invented provider-only detail"}
        })))
        .expect(4)
        .mount(&server)
        .await;
    let executor = ReadExecutor::with_client(
        ApiOrigin::X,
        Arc::new(Loopback {
            origin: server.uri(),
            http: HttpxClient::default(),
        }),
    );
    let token = Secret::new("synthetic-user-context".to_owned());
    let cancel = CancellationToken::new();
    let document = "{ profile: accountMe { userId:id username } }";
    let (plan, projection) = Projection::plan(document, REMAINING).unwrap();
    let mut memory = UserMemory::from_json(r#"[{"id":"901","username":"old_author"}]"#).unwrap();
    let direct = executor
        .execute_read_bearer_with_user_memory(&plan, &token, &cancel, &mut memory)
        .await;
    let (_, cached_projection) = Projection::plan(document, REMAINING).unwrap();
    let cached = execute_cached_read(
        std::path::Path::new("invalid-relative-cache-root"),
        &executor,
        &plan,
        &token,
        &cancel,
        &SystemClock,
    )
    .await;
    assert!(cached.cache_status.is_none());
    assert!(cached.unavailable_count.is_none());
    let expected = json!({"data":{"profile":{"userId":"901","username":"kite_profile"}}});
    let legacy = json!({"queryTemplate":document, "providerFailure":"output"});
    let structured = json!({
        "operation":"accountMe","select":{"id":true,"name":true},"providerFailure":"output"
    });
    let cases = [
        (projection, direct, expected.clone()),
        (cached_projection, cached.report, expected.clone()),
        sdk_account_me(&executor, &token, &cancel, &legacy, expected).await,
        sdk_account_me(
            &executor,
            &token,
            &cancel,
            &structured,
            json!({"data":{"accountMe":{"id":"901","name":"Invented Name"}}}),
        )
        .await,
    ];
    for (projection, report, expected) in cases {
        let ReadOutcome::Page(page) = report.result.unwrap() else {
            panic!("expected account profile")
        };
        assert!(report.failure.is_none());
        assert!(report.user_memory.is_none());
        assert_eq!(projection.project(page).unwrap(), expected);
        let usage = report.resource_usage.unwrap();
        assert_eq!(usage.http_responses, 1);
        assert_eq!(usage.successful_responses, 1);
        assert_eq!(usage.unclassified_resources, 0);
        let [user] = usage.resources.as_slice() else {
            panic!("expected a single observed user")
        };
        assert_eq!(user.kind, ResourceKind::User);
        assert_eq!(
            user.id_hash,
            "26d30fc6afd88138cbe719a7e9fcec3b8fc5acf3a60baf902ba5045551a6f62b"
        );
        assert!(
            !serde_json::to_string(&usage)
                .unwrap()
                .contains("kite_profile")
        );
    }
    assert_eq!(memory.get("901").unwrap().username(), "old_author");
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 4);
    assert!(requests.iter().all(|request| {
        request.url.query() == Some("user.fields=id%2Cname%2Cusername") && request.body.is_empty()
    }));
    server.verify().await;
}

async fn sdk_account_me(
    executor: &ReadExecutor,
    token: &Secret,
    cancel: &CancellationToken,
    config: &Value,
    expected: Value,
) -> (
    Projection,
    noko_plugin_x_read::recent_search::execute::ReadReport,
    Value,
) {
    let PlannedRead { plan, projection } = plan_read(config, TIMEOUT, REMAINING).unwrap().unwrap();
    let ReadPlan::AccountMe(account) = &plan else {
        panic!("expected accountMe plan")
    };
    assert_eq!(account.policy.provider_failure, ProviderFailure::Output);
    assert_eq!(account.policy.timeout, REMAINING);
    assert_eq!(account.policy.retries, 0);
    let report = executor
        .execute_read_bearer_with_diagnostics(&plan, token, cancel)
        .await;
    (projection.unwrap(), report, expected)
}

#[tokio::test]
async fn account_me_provider_rejection_and_invalid_profile_use_static_errors() {
    for (status, payload, expected) in [
        (
            403,
            json!({"detail":"invented provider authentication detail"}),
            RecentSearchError::ProviderStatus(http::StatusCode::FORBIDDEN),
        ),
        (
            200,
            json!({"data":{"id":"901","username":"kite_profile","name":null}}),
            RecentSearchError::InvalidPayload("accountMe provider profile is invalid"),
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/2/users/me"))
            .respond_with(ResponseTemplate::new(status).set_body_json(payload))
            .expect(1)
            .mount(&server)
            .await;
        let executor = ReadExecutor::with_client(
            ApiOrigin::X,
            Arc::new(Loopback {
                origin: server.uri(),
                http: HttpxClient::default(),
            }),
        );
        let (plan, _) = Projection::plan("{ accountMe { id } }", REMAINING).unwrap();
        let report = executor
            .execute_read_bearer_with_diagnostics(
                &plan,
                &Secret::new("synthetic-user-context".into()),
                &CancellationToken::new(),
            )
            .await;
        assert_eq!(report.result, Err(expected));
        let failure = report.failure.unwrap();
        assert_eq!(failure.request_attempts, 1);
        assert_eq!(failure.retry_attempts, 0);
        assert_eq!(failure.http_status.unwrap().as_u16(), status);
        assert_eq!(report.resource_usage.unwrap().http_responses, 1);
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[test]
fn account_me_rejects_non_profile_fields_and_arguments() {
    for document in [
        "{accountMe(id: \"901\") { id }}",
        "{accountMe { id { name } }}",
        "{accountMe { email }}",
        "mutation {accountMe { id }}",
    ] {
        assert!(Projection::plan(document, REMAINING).is_err());
        assert!(plan_read(&json!({"queryTemplate":document}), TIMEOUT, REMAINING).is_err());
    }
    for config in [
        json!({"operation":"accountMe","arguments":{"id":"901"}}),
        json!({"operation":"accountMe","arguments":null}),
        json!({"operation":"accountMe","select":{"email":true}}),
    ] {
        assert!(plan_read(&config, TIMEOUT, REMAINING).is_err());
    }
}
