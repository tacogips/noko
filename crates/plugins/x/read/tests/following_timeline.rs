//! Wire contracts for the bounded following timeline workflow.

use std::{future::Future, pin::Pin, sync::Arc, time::Duration};

use bytes::Bytes;
use http::{Request, StatusCode, header::AUTHORIZATION};
use hyper::body::Incoming;
use noko_httpx::{HttpDoer, HttpxClient, HttpxError};
use noko_plugin_x_core::{env::Secret, memory::UserMemory};
use noko_plugin_x_read::{
    recent_search::execute::{
        ApiOrigin, ReadExecutor, ReadOutcome, ReadPage, ReadReport, RecentSearchError,
        ResourceKind, RetryStopReason,
    },
    sdk_reader::{ReadPlan, plan_read},
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

const TOKEN: &str = "synthetic-x-timeline-token";
const BUDGET: Duration = Duration::from_secs(4);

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

fn executor(server: &MockServer) -> ReadExecutor {
    ReadExecutor::with_client(
        ApiOrigin::X,
        Arc::new(Loopback {
            origin: server.uri(),
            http: HttpxClient::default(),
        }),
    )
}

fn plan(arguments: Value, failure: &str, budget: Duration) -> ReadPlan {
    plan_read(
        &json!({"operation":"followingTimeline","arguments":arguments,"providerFailure":failure}),
        budget,
        budget,
    )
    .unwrap()
    .unwrap()
    .plan
}

async fn execute(server: &MockServer, plan: &ReadPlan) -> ReadReport {
    executor(server)
        .execute_read_bearer_with_diagnostics(
            plan,
            &Secret::new(TOKEN.to_owned()),
            &CancellationToken::new(),
        )
        .await
}

async fn execute_with_memory(
    server: &MockServer,
    plan: &ReadPlan,
    cancel: &CancellationToken,
    memory: &mut UserMemory,
) -> ReadReport {
    executor(server)
        .execute_read_bearer_with_user_memory(plan, &Secret::new(TOKEN.to_owned()), cancel, memory)
        .await
}

fn request(endpoint: &str) -> wiremock::MockBuilder {
    Mock::given(method("GET"))
        .and(path(endpoint))
        .and(header("authorization", format!("Bearer {TOKEN}").as_str()))
}

fn account() -> wiremock::MockBuilder {
    request("/2/users/me").and(query_param("user.fields", "id"))
}

fn following(limit: &str) -> wiremock::MockBuilder {
    request("/2/users/50/following")
        .and(query_param("max_results", limit))
        .and(query_param("user.fields", "id,name,username"))
}

fn tweets(id: &str) -> wiremock::MockBuilder {
    request(&format!("/2/users/{id}/tweets"))
        .and(query_param("max_results", "5"))
        .and(query_param(
            "tweet.fields",
            "attachments,author_id,conversation_id,created_at,entities,in_reply_to_user_id,note_tweet,public_metrics,referenced_tweets",
        ))
        .and(query_param(
            "expansions",
            "author_id,attachments.media_keys,referenced_tweets.id",
        ))
        .and(query_param("user.fields", "id,name,username"))
        .and(query_param(
            "media.fields",
            "alt_text,duration_ms,height,media_key,preview_image_url,type,url,variants,width",
        ))
}

async fn assert_trace(server: &MockServer, endpoints: &[&str]) {
    let requests = server.received_requests().await.unwrap();
    let actual = requests
        .iter()
        .map(|request| request.url.path())
        .collect::<Vec<_>>();
    assert_eq!(actual, endpoints);
}

#[tokio::test]
async fn follows_bounded_prefix_keeps_empty_middle_shard_and_projects_global_order() {
    let server = MockServer::start().await;
    account()
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":{"id":"50"}})))
        .expect(1)
        .mount(&server)
        .await;
    following("3")
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data":[{"id":"60"},{"id":"61"},{"id":"62"},{"id":"63"}],
            "meta":{"result_count":4,"next_token":"untouched-follow-cursor"}
        })))
        .expect(1)
        .mount(&server)
        .await;
    tweets("60").respond_with(ResponseTemplate::new(200).set_body_json(json!({
        "data":[
            {"id":"601","text":"older sibling","author_id":"60","created_at":"2025-03-10T08:25:00Z"},
            {"id":"602","text":"tie first","author_id":"60","created_at":"2025-03-10T08:30:00Z",
                "public_metrics":{"like_count":17},"referenced_posts":[{"id":"604","type":"quoted"}]},
            {"id":"603","text":"promotion","created_at":"2025-03-10T08:31:00Z",
                "promoted_metrics":{"impression_count":1}}
        ],
        "includes":{"users":[{"id":"60","username":"fixture_follow"}],
            "posts":[{"id":"604","text":"modern include"}]},
        "meta":{"result_count":3,"next_token":"untouched-post-cursor"}
    }))).expect(1).mount(&server).await;
    tweets("61")
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "meta":{"result_count":0}
        })))
        .expect(1)
        .mount(&server)
        .await;
    tweets("62")
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data":[{"id":"621","text":"tie second","created_at":"2025-03-10T09:30:00+01:00"}]
        })))
        .expect(1)
        .mount(&server)
        .await;

    let report = execute(
        &server,
        &plan(
            json!({
                "maxResults":3,"maxUsers":3,"maxResultsPerUser":5
            }),
            "fail",
            BUDGET,
        ),
    )
    .await;
    let Ok(ReadOutcome::Page(ReadPage::FollowingTimeline(page))) = report.result else {
        panic!(
            "expected following timeline page, received {:?}",
            report.result
        );
    };
    let ids = page
        .posts
        .iter()
        .map(|post| post["id"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(ids, ["602", "621"]);
    assert_eq!(page.posts[0]["author"]["username"], "fixture_follow");
    assert_eq!(page.posts[0]["quote"]["text"], "modern include");
    assert_eq!(page.posts[0]["metrics"]["likeCount"], 17);
    assert_eq!(page.page_info.result_count, 3);
    assert!(page.page_info.next_token.is_none());
    assert!(report.failure.is_none());
    let usage = report.resource_usage.unwrap();
    assert_eq!(usage.http_responses, 5);
    assert_eq!(usage.successful_responses, 5);
    assert_eq!(
        usage
            .resources
            .iter()
            .filter(|item| item.kind == ResourceKind::Post)
            .count(),
        5
    );
    let diagnostic = serde_json::to_string(&usage).unwrap();
    assert!(!diagnostic.contains("promotion"));
    assert!(!diagnostic.contains("\"602\""));
    assert_trace(
        &server,
        &[
            "/2/users/me",
            "/2/users/50/following",
            "/2/users/60/tweets",
            "/2/users/61/tweets",
            "/2/users/62/tweets",
        ],
    )
    .await;
}

#[tokio::test]
async fn failed_required_shard_discards_accumulated_data_without_retry() {
    let server = MockServer::start().await;
    account()
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":{"id":"50"}})))
        .expect(1)
        .mount(&server)
        .await;
    following("3")
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data":[{"id":"60"},{"id":"61"},{"id":"62"}]
        })))
        .expect(1)
        .mount(&server)
        .await;
    tweets("60")
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data":[{"id":"601","text":"valid prior post"}]
        })))
        .expect(1)
        .mount(&server)
        .await;
    tweets("61")
        .respond_with(ResponseTemplate::new(429).set_body_json(json!({
            "detail":"synthetic irrelevant private provider content"
        })))
        .expect(1)
        .mount(&server)
        .await;

    let mut memory = UserMemory::from_json("[]").unwrap();
    let report = execute_with_memory(
        &server,
        &plan(
            json!({"maxUsers":3,"maxResultsPerUser":5}),
            "output",
            BUDGET,
        ),
        &CancellationToken::new(),
        &mut memory,
    )
    .await;
    assert!(report.user_memory.is_none());
    assert!(memory.get("60").is_none());
    assert_eq!(
        report.result,
        Ok(ReadOutcome::ProviderFailure(StatusCode::TOO_MANY_REQUESTS))
    );
    let failure = report.failure.unwrap();
    assert_eq!(failure.request_attempts, 4);
    assert_eq!(failure.retry_attempts, 0);
    assert_eq!(failure.stop_reason, RetryStopReason::RetryDisabled);
    assert_eq!(failure.http_status, Some(StatusCode::TOO_MANY_REQUESTS));
    let usage = report.resource_usage.unwrap();
    assert_eq!(usage.http_responses, 4);
    assert_eq!(usage.successful_responses, 3);
    assert_eq!(
        usage
            .resources
            .iter()
            .filter(|item| item.kind == ResourceKind::Post)
            .count(),
        1
    );
    assert_trace(
        &server,
        &[
            "/2/users/me",
            "/2/users/50/following",
            "/2/users/60/tweets",
            "/2/users/61/tweets",
        ],
    )
    .await;
}

#[tokio::test]
async fn malformed_following_page_and_unsafe_provider_id_stop_dispatch() {
    let cases = [
        json!({"data":[],"meta":{"result_count":1}}),
        json!({"data":[],"meta":{"result_count":"0"}}),
        json!({"data":[{"id":"not/a/provider/id"}]}),
        json!({}),
    ];
    for invalid in cases {
        let server = MockServer::start().await;
        account()
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":{"id":"50"}})))
            .expect(1)
            .mount(&server)
            .await;
        following("25")
            .respond_with(ResponseTemplate::new(200).set_body_json(invalid))
            .expect(1)
            .mount(&server)
            .await;
        let report = execute(&server, &plan(json!({}), "fail", BUDGET)).await;
        assert!(matches!(
            report.result,
            Err(RecentSearchError::InvalidPayload(_))
        ));
        let failure = report.failure.unwrap();
        assert_eq!(failure.request_attempts, 2);
        assert_eq!(failure.stop_reason, RetryStopReason::NonRetryable);
        assert_trace(&server, &["/2/users/me", "/2/users/50/following"]).await;
    }
}

#[tokio::test]
async fn later_requests_share_the_original_deadline() {
    let server = MockServer::start().await;
    let delay = Duration::from_millis(300);
    account()
        .respond_with(
            ResponseTemplate::new(200)
                .set_delay(delay)
                .set_body_json(json!({"data":{"id":"50"}})),
        )
        .expect(1)
        .mount(&server)
        .await;
    following("25")
        .respond_with(
            ResponseTemplate::new(200)
                .set_delay(delay)
                .set_body_json(json!({"data":[{"id":"60"}]})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let report = execute(
        &server,
        &plan(json!({}), "fail", Duration::from_millis(480)),
    )
    .await;
    assert_eq!(report.result, Err(RecentSearchError::TimedOut));
    let failure = report.failure.unwrap();
    assert_eq!(failure.request_attempts, 2);
    assert_eq!(failure.http_status, None);
    assert_eq!(failure.stop_reason, RetryStopReason::RetryDisabled);
    let usage = report.resource_usage.unwrap();
    assert_eq!(usage.http_responses, 1);
    assert_eq!(usage.unclassified_resources, 1);
    assert_trace(&server, &["/2/users/me", "/2/users/50/following"]).await;
}

#[tokio::test]
async fn direct_plan_cannot_enable_retry_and_cancellation_stops_before_transport() {
    let server = MockServer::start().await;
    let mut retry_plan = plan(json!({}), "fail", BUDGET);
    let ReadPlan::FollowingTimeline(ref mut retry) = retry_plan else {
        panic!("expected following plan");
    };
    retry.policy.retries = 1;
    let report = execute(&server, &retry_plan).await;
    assert_eq!(report.result, Err(RecentSearchError::InvalidRequest));
    assert_eq!(report.failure.unwrap().request_attempts, 0);
    let cancel = CancellationToken::new();
    cancel.cancel();
    let mut memory = UserMemory::from_json("[]").unwrap();
    let report = execute_with_memory(
        &server,
        &plan(json!({}), "fail", BUDGET),
        &cancel,
        &mut memory,
    )
    .await;
    assert_eq!(report.result, Err(RecentSearchError::Cancelled));
    assert_eq!(report.failure.unwrap().request_attempts, 0);
    assert!(report.user_memory.is_none());
    assert_eq!(memory.entries().len(), 0);
    assert_trace(&server, &[]).await;
}

#[tokio::test]
async fn memory_fills_only_local_authors_and_learns_used_primary_expansions() {
    let server = MockServer::start().await;
    account()
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":{"id":"50"}})))
        .expect(2)
        .mount(&server)
        .await;
    following("1")
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data":[{"id":"60"}]
        })))
        .expect(2)
        .mount(&server)
        .await;
    tweets("60").respond_with(ResponseTemplate::new(200).set_body_json(json!({
        "data":[
            {"id":"601","text":"cached author","author_id":"77","created_at":"2025-03-10T08:33:00Z"},
            {"id":"602","text":"new primary author","author_id":"78","created_at":"2025-03-10T08:32:00Z",
                "referenced_posts":[{"id":"605","type":"quoted"}]},
            {"id":"603","text":"missing author","author_id":"90","created_at":"2025-03-10T08:31:00Z"},
            {"id":"604","text":"outside top-k","author_id":"80","created_at":"2025-03-10T08:30:00Z"}
        ],
        "includes":{
            "users":[{"id":"78","username":"primary_author"},
                {"id":"79","username":"quoted_author"},
                {"id":"80","username":"trimmed_author"},
                {"id":"81","username":"unbound_author"}],
            "posts":[{"id":"605","text":"selected quote","author_id":"79"},
                {"id":"606","text":"orphan include","author_id":"81"}]
        }
    }))).expect(2).mount(&server).await;

    let plan = plan(
        json!({"maxResults":3,"maxUsers":1,"maxResultsPerUser":5}),
        "fail",
        BUDGET,
    );
    let plain = execute(&server, &plan).await;
    let mut memory = UserMemory::from_json(r#"[{"id":"77","username":"cached_author"}]"#).unwrap();
    let with_memory =
        execute_with_memory(&server, &plan, &CancellationToken::new(), &mut memory).await;
    assert_eq!(plain.resource_usage, with_memory.resource_usage);
    let Ok(ReadOutcome::Page(ReadPage::FollowingTimeline(page))) = with_memory.result else {
        panic!("expected timeline with memory");
    };
    assert_eq!(page.posts[0]["author"]["username"], "cached_author");
    assert_eq!(page.posts[1]["author"]["username"], "primary_author");
    assert_eq!(
        page.posts[1]["quote"]["author"]["username"],
        "quoted_author"
    );
    assert!(page.posts[2]["author"].is_null());
    let report = with_memory.user_memory.unwrap();
    assert_eq!(report.unavailable_count, 1);
    let delta = report
        .delta
        .iter()
        .map(|user| user.id())
        .collect::<Vec<_>>();
    assert_eq!(delta, ["78", "79"]);
    assert!(memory.get("80").is_none());
    assert!(memory.get("81").is_none());
    assert_trace(
        &server,
        &[
            "/2/users/me",
            "/2/users/50/following",
            "/2/users/60/tweets",
            "/2/users/me",
            "/2/users/50/following",
            "/2/users/60/tweets",
        ],
    )
    .await;
}
