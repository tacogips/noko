use super::*;
use crate::sdk_reader::plan_recent_search;
use hyper::body::Incoming;
use serde_json::{Value, json};
use std::{
    future::Future,
    pin::Pin,
    sync::atomic::{AtomicUsize, Ordering},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    sync::oneshot,
};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header as match_header, method, path},
};

const FIRST_POST_ID: &str = "9999000000000000001";
const LAST_POST_ID: &str = "9999000000000000002";
const FIXTURE_AUTHOR_ID: &str = "9999000000000000003";

#[tokio::test]
async fn both_read_routes_preserve_mixed_authors_and_bounded_declared_coverage() {
    use crate::{graphql_read::Projection, post_lookup::POST_LOOKUP_PATH};
    use wiremock::matchers::query_param;

    let server = MockServer::start().await;
    let fixture = json!({
        "data":[
            {"id":"901","author_id":"51","text":"short", "note_tweet":{"text":"invented long post"},
             "referenced_tweets":[{"id":"904","type":"quoted"},{"id":"905","type":"replied_to"},
                                  {"id":"909","type":"retweeted"}]},
            {"id":"902","author_id":"52","text":"unknown author","note_tweet":{"text":"   "}}
        ],
        "includes":{
            "users":[{"id":"51","username":"invented_user","name":"Invented Person","private":"ignored"}],
            "tweets":[
                {"id":"904","author_id":"52","text":"invented quote",
                 "attachments":{"media_keys":["photo_1","missing_2","unsupported_3","video_4","photo_1"]},
                 "referenced_tweets":[{"id":"906","type":"quoted"}]},
                {"id":"905","author_id":"51","text":"filtered","promoted_metrics":{"like_count":0}},
                {"id":"906","author_id":"51","text":"invented nested quote",
                 "referenced_tweets":[{"id":"901","type":"retweeted"}]}
            ],
            "media":[
                {"media_key":"photo_1","type":"photo","url":"https://media.example.test/file.png"},
                {"media_key":"unsupported_3","type":"video","variants":[{"content_type":"application/x-mpegURL","url":"https://media.example.test/playlist"}]},
                {"media_key":"video_4","type":"video","variants":[
                    {"content_type":"video/mp4","bit_rate":128,"url":"https://media.example.test/small.mp4"},
                    {"content_type":"video/mp4","bit_rate":256,"url":"https://media.example.test/large.mp4"}
                ]}
            ]
        }
    });
    let transport = LoopbackClient::new(server.uri());
    let executor = ReadExecutor::with_client(ApiOrigin::X, transport.clone());
    let token = Secret::new("offline-coverage-fixture".to_owned());
    for (operation, endpoint) in [
        (r#"searchPosts(query:"invented")"#, RECENT_SEARCH_PATH),
        (r#"posts(ids:["901","902"])"#, POST_LOOKUP_PATH),
    ] {
        Mock::given(method("GET"))
            .and(path(endpoint))
            .and(query_param(
                "tweet.fields",
                "attachments,author_id,note_tweet,referenced_tweets",
            ))
            .and(query_param(
                "expansions",
                "author_id,attachments.media_keys,referenced_tweets.id",
            ))
            .and(query_param(
                "media.fields",
                "alt_text,duration_ms,height,media_key,preview_image_url,type,url,variants,width",
            ))
            .and(query_param("user.fields", "id,name,username"))
            .respond_with(ResponseTemplate::new(200).set_body_json(&fixture))
            .expect(1)
            .mount(&server)
            .await;

        let selection = r#"posts {
            id text author { id username name }
            referenceCoverageComplete referenceAvailability { postId relation status reason }
            references { id relation } referencedPosts { id relation author { id } }
            quote { id author { id } mediaCoverageComplete media { sourceUrl contentType }
                mediaAvailability { mediaKey status reason }
                quote { id author { id } referenceCoverageComplete referenceAvailability { reason } }
            }
        }"#;
        let document = format!("{{ page: {operation} {{ {selection} }} }}");
        let (plan, projection) = Projection::plan(&document, Duration::from_secs(3)).unwrap();
        let report = executor
            .execute_read_bearer_with_diagnostics(&plan, &token, &CancellationToken::new())
            .await;
        let ReadOutcome::Page(page) = report.result.unwrap() else {
            panic!("expected page")
        };
        assert_eq!(report.resource_usage.unwrap().resources.len(), 9);
        let result = projection.project(page).unwrap();
        let posts = result["data"]["page"]["posts"].as_array().unwrap();
        assert_eq!(posts[0]["text"], "invented long post");
        assert_eq!(
            posts[0]["author"],
            json!({"id":"51","username":"invented_user","name":"Invented Person"})
        );
        assert_eq!(
            posts[0]["referenceAvailability"],
            json!([
                {"postId":"904","relation":"quoted","status":"available","reason":"returned"},
                {"postId":"905","relation":"replied_to","status":"unknown","reason":"filtered"},
                {"postId":"909","relation":"retweeted","status":"unknown","reason":"missing"}
            ])
        );
        assert_eq!(posts[0]["referenceCoverageComplete"], false);
        assert_eq!(
            posts[0]["references"][2],
            json!({"id":"909","relation":"retweeted"})
        );
        assert_eq!(
            posts[0]["referencedPosts"],
            json!([{"id":"904","relation":"quoted","author":null}])
        );
        assert_eq!(posts[1]["id"], "902");
        assert_eq!(posts[1]["text"], "unknown author");
        assert_eq!(posts[1]["author"], Value::Null);
        assert_eq!(posts[1]["referenceCoverageComplete"], true);
        let quote = &posts[0]["quote"];
        assert_eq!(
            quote["media"],
            json!([
                {"sourceUrl":"https://media.example.test/file.png","contentType":"image/png"},
                {"sourceUrl":"https://media.example.test/large.mp4","contentType":"video/mp4"}
            ])
        );
        assert_eq!(
            quote["mediaAvailability"],
            json!([
                {"mediaKey":"photo_1","status":"available","reason":"returned"},
                {"mediaKey":"missing_2","status":"unknown","reason":"missing"},
                {"mediaKey":"unsupported_3","status":"unknown","reason":"unsupported"},
                {"mediaKey":"video_4","status":"available","reason":"returned"}
            ])
        );
        assert_eq!(quote["mediaCoverageComplete"], false);
        assert_eq!(
            quote["quote"],
            json!({"id":"906","author":{"id":"51"},
            "referenceCoverageComplete":false,"referenceAvailability":[{"reason":"depth-limit"}]})
        );
    }
    assert_eq!(transport.calls.load(Ordering::SeqCst), 2);
    server.verify().await;
}

pub(super) struct LoopbackClient {
    local_origin: String,
    client: HttpxClient,
    calls: AtomicUsize,
}

impl LoopbackClient {
    pub(super) fn new(local_origin: String) -> Arc<Self> {
        Arc::new(Self {
            local_origin,
            client: HttpxClient::default(),
            calls: AtomicUsize::new(0),
        })
    }
}

impl HttpDoer for LoopbackClient {
    fn execute<'a>(
        &'a self,
        mut request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<http::Response<Incoming>, HttpxError>> + Send + 'a>>
    {
        assert_eq!(request.uri().scheme_str(), Some("https"));
        assert_eq!(request.uri().host(), Some("api.x.com"));
        assert!(request.headers()[header::AUTHORIZATION].is_sensitive());
        assert!(!request.headers().contains_key(header::COOKIE));
        assert!(request.body().is_empty());
        self.calls.fetch_add(1, Ordering::SeqCst);
        let target = request.uri().path_and_query().unwrap();
        *request.uri_mut() = format!("{}{target}", self.local_origin).parse().unwrap();
        self.client.execute(request, cancel)
    }
}

fn plan(cursor: &str, policy: &str, timeout: Duration) -> RecentSearchPlan {
    plan_recent_search(
        &json!({
            "operation": "searchPosts",
            "arguments": { "query": "\"noko-offline-synthetic-fixture\"", "nextToken": cursor },
            "providerFailure": policy,
        }),
        Duration::from_secs(30),
        timeout,
    )
    .unwrap()
    .unwrap()
}

#[tokio::test]
async fn exact_lookup_dispatches_one_read_and_projects_partial_results() {
    use crate::{graphql_read::Projection, post_lookup::POST_LOOKUP_PATH};
    use wiremock::matchers::query_param;

    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(POST_LOOKUP_PATH))
        .and(query_param("ids", "905,901,902,903,904,906"))
        .and(match_header(
            "authorization",
            "Bearer offline-lookup-fixture",
        ))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data": [
                {"id":"901", "text":"first invented post", "extra":"unselected"},
                {"id":"902", "text":"filtered invented post", "promoted_metrics":{"like_count":0}},
                {"id":"905", "text":"second invented post"},
                {"id":"901", "text":"duplicate invented post"},
                {"id":"999", "text":"unrequested invented post"}
            ],
            "errors": [
                {"resource_type":"tweet", "resource_id":"903",
                 "type":"https://api.x.com/2/problems/resource-not-found",
                 "detail":"unselected provider diagnostic"},
                {"resource_type":"tweet", "parameter":"ids", "value":"904",
                 "type":"https://api.x.com/2/problems/not-authorized-for-resource"}
            ]
        })))
        .expect(1)
        .mount(&server)
        .await;

    let (plan, projection) = Projection::plan(
        r#"{ batch: posts(ids:["905", 901, "902", "903", "904", "906", "905"]) {
            posts { id body: text }
            status: lookupAvailability { postId status reason }
            pageInfo { resultCount nextToken }
        } }"#,
        Duration::from_secs(3),
    )
    .unwrap();
    let cancel = CancellationToken::new();
    let transport = LoopbackClient::new(server.uri());
    let executor = ReadExecutor::with_client(ApiOrigin::X, transport.clone());
    let token = Secret::new("offline-lookup-fixture".to_owned());
    let ReadOutcome::Page(page) = executor
        .execute_read_bearer(&plan, &token, &cancel)
        .await
        .unwrap()
    else {
        panic!("expected exact lookup page")
    };
    assert_eq!(
        projection.project(page).unwrap(),
        json!({"data":{"batch":{
            "posts":[{"id":"905","body":"second invented post"},{"id":"901","body":"first invented post"}],
            "status":[
                {"postId":"905","status":"available","reason":"returned"},
                {"postId":"901","status":"available","reason":"returned"},
                {"postId":"902","status":"unknown","reason":"filtered"},
                {"postId":"903","status":"unavailable","reason":"not-found"},
                {"postId":"904","status":"unavailable","reason":"forbidden"},
                {"postId":"906","status":"unknown","reason":"missing"}
            ],
            "pageInfo":{"resultCount":2,"nextToken":null}
        }}})
    );
    assert_eq!(transport.calls.load(Ordering::SeqCst), 1);
    server.verify().await;
}

#[tokio::test]
async fn retained_client_repeats_safe_embedded_reads_across_status_and_credentials() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(RECENT_SEARCH_PATH))
        .and(match_header(
            "authorization",
            "Bearer fake-offline-fixture-first",
        ))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("set-cookie", "fixture=first")
                .set_body_json(json!({
                    "data": [{
                        "id": FIRST_POST_ID,
                        "text": "Invented fixture post from a synthetic account",
                        "author_id": FIXTURE_AUTHOR_ID
                    }],
                    "meta": {
                        "result_count": 1,
                        "newest_id": FIRST_POST_ID,
                        "oldest_id": FIRST_POST_ID,
                        "next_token": "opaque+/%2F=="
                    }
                })),
        )
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path(RECENT_SEARCH_PATH))
        .and(match_header(
            "authorization",
            "Bearer fake-offline-fixture-rate",
        ))
        .respond_with(ResponseTemplate::new(429).set_body_string("opaque provider detail"))
        .expect(2)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path(RECENT_SEARCH_PATH))
        .and(match_header(
            "authorization",
            "Bearer fake-offline-fixture-last",
        ))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data": [{
                "id": LAST_POST_ID,
                "text": "Invented terminal fixture post",
                "author_id": FIXTURE_AUTHOR_ID
            }],
            "meta": {"result_count": 1, "oldest_id": LAST_POST_ID}
        })))
        .expect(1)
        .mount(&server)
        .await;

    let transport = LoopbackClient::new(server.uri());
    let executor = RecentSearchExecutor::with_client(ApiOrigin::X, transport.clone());
    assert_eq!(
        executor.signature_base_uri(),
        "https://api.x.com/2/tweets/search/recent"
    );
    let cancel = CancellationToken::new();
    let timeout = Duration::from_secs(5);

    let RecentSearchOutcome::Page(first) = executor
        .execute_bearer(
            &plan("seed", "fail", timeout),
            &Secret::new("fake-offline-fixture-first".to_owned()),
            &cancel,
        )
        .await
        .unwrap()
    else {
        panic!("expected first page")
    };
    let cursor = first.page_info.next_token.unwrap();
    let mut outcome = executor
        .execute(
            &plan(&cursor, "output", timeout),
            HeaderValue::from_static("Bearer fake-offline-fixture-rate"),
            &cancel,
        )
        .await;
    assert_eq!(
        outcome,
        Ok(RecentSearchOutcome::ProviderFailure(
            StatusCode::TOO_MANY_REQUESTS
        ))
    );
    outcome = executor
        .execute(
            &plan(&cursor, "fail", timeout),
            HeaderValue::from_static("Bearer fake-offline-fixture-rate"),
            &cancel,
        )
        .await;
    assert_eq!(
        outcome,
        Err(RecentSearchError::ProviderStatus(
            StatusCode::TOO_MANY_REQUESTS
        ))
    );
    let RecentSearchOutcome::Page(last) = executor
        .execute(
            &plan(&cursor, "fail", timeout),
            HeaderValue::from_static("Bearer fake-offline-fixture-last"),
            &cancel,
        )
        .await
        .unwrap()
    else {
        panic!("expected terminal page")
    };
    assert_eq!(
        last.posts,
        vec![json!({
            "id": LAST_POST_ID,
            "text": "Invented terminal fixture post",
            "author_id": FIXTURE_AUTHOR_ID
        })]
    );
    assert_eq!(
        serde_json::to_value(last).unwrap()["pageInfo"]["nextToken"],
        Value::Null
    );
    assert_eq!(transport.calls.load(Ordering::SeqCst), 4);
    let requests = server.received_requests().await.unwrap();
    for request in &requests[1..] {
        assert!(
            request
                .url
                .query()
                .unwrap()
                .contains("next_token=opaque%2B%2F%252F%3D%3D")
        );
        assert_eq!(
            request
                .url
                .query_pairs()
                .find(|(name, _)| name == "next_token")
                .unwrap()
                .1,
            cursor
        );
        assert!(!request.headers.contains_key(header::COOKIE));
    }
}

#[tokio::test]
async fn retains_bounded_responses_and_refuses_invalid_or_cancelled_requests() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(RECENT_SEARCH_PATH))
        .respond_with(ResponseTemplate::new(200).set_body_string("R".repeat(65)))
        .expect(1)
        .mount(&server)
        .await;
    let transport = LoopbackClient::new(server.uri());
    let executor = RecentSearchExecutor::with_client(ApiOrigin::X, transport.clone())
        .with_response_limit(NonZeroU64::new(64).unwrap());
    let plan = plan("seed", "fail", Duration::from_secs(5));
    let cancel = CancellationToken::new();
    assert_eq!(
        executor
            .execute(&plan, HeaderValue::from_static("Basic fixture"), &cancel)
            .await,
        Err(RecentSearchError::InvalidAuthorization)
    );
    assert_eq!(
        executor
            .execute(
                &plan,
                HeaderValue::from_static("Bearer fake-offline-fixture-bounded"),
                &cancel,
            )
            .await,
        Err(RecentSearchError::ResponseTooLarge { limit: 64 })
    );
    cancel.cancel();
    assert_eq!(
        executor
            .execute(
                &plan,
                HeaderValue::from_static("Bearer fake-offline-fixture-cancelled"),
                &cancel,
            )
            .await,
        Err(RecentSearchError::Cancelled)
    );
    assert_eq!(transport.calls.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn spend_cap_is_classified_only_from_allowlisted_bounded_problem_types() {
    let server = MockServer::start().await;
    for (token, payload, known) in [
        (
            "fixture-current",
            json!({
                "type": "https://api.x.com/2/problems/spend-cap-reached",
                "title": "invented title",
                "detail": "invented detail",
                "client_id": "invented client"
            }),
            true,
        ),
        (
            "fixture-legacy",
            json!({"errors": [
                {"type": "https://api.twitter.com/2/problems/spend-cap-reached"}
            ]}),
            true,
        ),
        (
            "fixture-untrusted",
            json!({
                "type": "https://example.invalid/2/problems/spend-cap-reached",
                "title": "https://api.x.com/2/problems/spend-cap-reached"
            }),
            false,
        ),
        (
            "fixture-oversized",
            json!({
                "type": "https://api.x.com/2/problems/spend-cap-reached",
                "detail": "x".repeat(16 * 1024)
            }),
            false,
        ),
    ] {
        Mock::given(method("GET"))
            .and(path(RECENT_SEARCH_PATH))
            .and(match_header("authorization", format!("Bearer {token}")))
            .respond_with(ResponseTemplate::new(403).set_body_json(payload))
            .expect(2)
            .mount(&server)
            .await;
        let transport = LoopbackClient::new(server.uri());
        let executor = RecentSearchExecutor::with_client(ApiOrigin::X, transport.clone());
        let output = executor
            .execute_bearer(
                &plan("seed", "output", Duration::from_secs(5)),
                &Secret::new(token.to_owned()),
                &CancellationToken::new(),
            )
            .await;
        let fail = executor
            .execute_bearer(
                &plan("seed", "fail", Duration::from_secs(5)),
                &Secret::new(token.to_owned()),
                &CancellationToken::new(),
            )
            .await;
        let forbidden = StatusCode::FORBIDDEN;
        let classified = ProviderProblem::SpendCapReached;
        if known {
            assert_eq!(
                output,
                Ok(RecentSearchOutcome::ProviderFailureWithProblem(
                    forbidden, classified
                ))
            );
            assert_eq!(
                fail,
                Err(RecentSearchError::ProviderStatusWithProblem(
                    forbidden, classified
                ))
            );
        } else {
            assert_eq!(output, Ok(RecentSearchOutcome::ProviderFailure(forbidden)));
            assert_eq!(fail, Err(RecentSearchError::ProviderStatus(forbidden)));
        }
        assert_eq!(transport.calls.load(Ordering::SeqCst), 2);
    }
    server.verify().await;
}

#[tokio::test]
async fn stalled_provider_diagnostic_retains_the_original_http_status() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let local_origin = format!("http://{}", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (mut connection, _) = listener.accept().await.unwrap();
        let mut request = [0; 1024];
        assert!(connection.read(&mut request).await.unwrap() > 0);
        connection
            .write_all(
                b"HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nContent-Length: 128\r\n\r\n{",
            )
            .await
            .unwrap();
        std::future::pending::<()>().await;
    });
    let executor =
        RecentSearchExecutor::with_client(ApiOrigin::X, LoopbackClient::new(local_origin));
    let result = executor
        .execute(
            &plan("seed", "fail", Duration::from_secs(1)),
            HeaderValue::from_static("Bearer fake-offline-fixture-timeout"),
            &CancellationToken::new(),
        )
        .await;
    server.abort();
    assert_eq!(
        result,
        Err(RecentSearchError::ProviderStatus(StatusCode::FORBIDDEN))
    );
}

#[tokio::test]
async fn typed_graphql_routes_report_their_single_transport_attempt_on_failure() {
    use crate::{graphql_read::Projection, post_lookup::POST_LOOKUP_PATH};

    let search = r#"{ searchPosts(query:"invented") { posts { id } } }"#;
    let lookup = r#"{ posts(ids:["901"]) { posts { id } } }"#;
    for (document, target, status, retryable, stop_reason) in [
        (
            search,
            RECENT_SEARCH_PATH,
            StatusCode::TOO_MANY_REQUESTS,
            true,
            RetryStopReason::RetryDisabled,
        ),
        (
            lookup,
            POST_LOOKUP_PATH,
            StatusCode::SERVICE_UNAVAILABLE,
            true,
            RetryStopReason::RetryDisabled,
        ),
        (
            lookup,
            POST_LOOKUP_PATH,
            StatusCode::FORBIDDEN,
            false,
            RetryStopReason::NonRetryable,
        ),
        (
            search,
            RECENT_SEARCH_PATH,
            StatusCode::OK,
            false,
            RetryStopReason::NonRetryable,
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path(target))
            .and(match_header("authorization", "Bearer retry-fixture"))
            .respond_with(ResponseTemplate::new(status.as_u16()).set_body_string("malformed"))
            .expect(1)
            .mount(&server)
            .await;
        let transport = LoopbackClient::new(server.uri());
        let executor = ReadExecutor::with_client(ApiOrigin::X, transport.clone());
        let (plan, _) = Projection::plan(document, Duration::from_secs(3)).unwrap();
        let report = executor
            .execute_read_bearer_with_diagnostics(
                &plan,
                &Secret::new("retry-fixture".to_owned()),
                &CancellationToken::new(),
            )
            .await;
        if status.is_success() {
            assert_eq!(report.result, Err(RecentSearchError::InvalidJson));
        } else {
            assert_eq!(
                report.result,
                Err(RecentSearchError::ProviderStatus(status))
            );
        }
        assert_eq!(
            report.failure,
            Some(RetryDiagnostics {
                request_attempts: 1,
                retry_attempts: 0,
                backoff_ms: 0,
                stop_reason,
                http_status: Some(status),
                retryable,
            })
        );
        assert_eq!(
            report.resource_usage,
            Some(ResourceUsage::unclassified(Some(status)))
        );
        assert_eq!(transport.calls.load(Ordering::SeqCst), 1);
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
        server.verify().await;
    }
}

#[tokio::test]
async fn reader_report_distinguishes_preflight_rejection_and_success() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(RECENT_SEARCH_PATH))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "meta": {"result_count": 0}
        })))
        .expect(1)
        .mount(&server)
        .await;
    let transport = LoopbackClient::new(server.uri());
    let executor = ReadExecutor::with_client(ApiOrigin::X, transport.clone());
    let plan = ReadPlan::RecentSearch(plan("seed", "fail", Duration::from_secs(3)));
    let token = Secret::new("retry-fixture".to_owned());
    let cancel = CancellationToken::new();
    let rejected = executor
        .execute_read_bearer_with_diagnostics(&plan, &Secret::new("".to_owned()), &cancel)
        .await;
    assert_eq!(
        rejected.result,
        Err(RecentSearchError::InvalidAuthorization)
    );
    assert_eq!(rejected.failure, Some(RetryDiagnostics::not_started()));
    assert_eq!(rejected.resource_usage, None);

    let cancelled = CancellationToken::new();
    cancelled.cancel();
    let rejected = executor
        .execute_read_bearer_with_diagnostics(&plan, &token, &cancelled)
        .await;
    assert_eq!(rejected.result, Err(RecentSearchError::Cancelled));
    assert_eq!(rejected.failure, Some(RetryDiagnostics::not_started()));
    assert_eq!(rejected.resource_usage, None);
    assert_eq!(transport.calls.load(Ordering::SeqCst), 0);

    let success = executor
        .execute_read_bearer_with_diagnostics(&plan, &token, &cancel)
        .await;
    assert!(matches!(success.result, Ok(ReadOutcome::Page(_))));
    assert_eq!(success.failure, None);
    let usage = success.resource_usage.unwrap();
    assert_eq!(usage.http_responses, 1);
    assert_eq!(usage.successful_responses, 1);
    assert_eq!(usage.unclassified_resources, 0);
    assert!(usage.resources.is_empty());
    assert_eq!(transport.calls.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn resource_usage_records_wire_posts_and_includes_before_projection_on_both_routes() {
    use crate::{graphql_read::Projection, post_lookup::POST_LOOKUP_PATH};
    use noko_clock::{FakeClock, InstantUtc};

    let arrival = "2026-11-30T00:15:00+09:00".parse::<InstantUtc>().unwrap();
    let clock = Arc::new(FakeClock::new(arrival));
    let server = MockServer::start().await;
    let body = json!({
        "data": [
            {"id": "901", "text": "invented private text", "author_id": "90100"},
            {"id": "902", "promoted_metrics": {"like_count": 1}},
            {"id": "999"}
        ],
        "includes": {
            "tweets": [{"id": "901"}],
            "users": [{"id": "901"}, {"username": "unclassified fixture"}],
            "media": [{"media_key": "901"}, {"media_key": "a".repeat(257)}]
        }
    });
    for path_match in [RECENT_SEARCH_PATH, POST_LOOKUP_PATH] {
        Mock::given(method("GET"))
            .and(path(path_match))
            .respond_with(ResponseTemplate::new(200).set_body_json(&body))
            .expect(1)
            .mount(&server)
            .await;
    }

    let transport = LoopbackClient::new(server.uri());
    let executor = ReadExecutor::with_client(ApiOrigin::X, transport.clone()).with_clock(clock);
    let token = Secret::new("resource-fixture-bearer".to_owned());
    let repeated = "655d1fb18f4c4e6bd4ed43a5ed8a2a09a1238186af81383db0dc5357133b3bd3";
    let expected = [
        (ResourceKind::Post, repeated),
        (
            ResourceKind::Post,
            "3de83d0a90c6cf9b34476d0534399c8e934a2d0949d6c63085a8798ae93daa1f",
        ),
        (
            ResourceKind::Post,
            "096189118e3bd649be7e1b47ab6ebda7af543292732349170fd8f7dfcf998f4c",
        ),
        (ResourceKind::Post, repeated),
        (
            ResourceKind::User,
            "26d30fc6afd88138cbe719a7e9fcec3b8fc5acf3a60baf902ba5045551a6f62b",
        ),
        (
            ResourceKind::Media,
            "23a62742930b7653945294558d078cc955d7f269badda97ec87dac40e16cd08a",
        ),
    ];
    for (document, projected) in [
        (
            r#"{ searchPosts(query:"invented") { pageInfo { resultCount } } }"#,
            json!({"data":{"searchPosts":{"pageInfo":{"resultCount":3}}}}),
        ),
        (
            r#"{ posts(ids:["901","902","903"]) { posts { id } } }"#,
            json!({"data":{"posts":{"posts":[{"id":"901"}]}}}),
        ),
    ] {
        let (plan, projection) = Projection::plan(document, Duration::from_secs(3)).unwrap();
        let report = executor
            .execute_read_bearer_with_diagnostics(&plan, &token, &CancellationToken::new())
            .await;
        let Ok(ReadOutcome::Page(page)) = report.result else {
            panic!("expected the typed page");
        };
        assert_eq!(projection.project(page).unwrap(), projected);
        assert_eq!(report.failure, None);
        let usage = report.resource_usage.unwrap();
        assert_eq!(usage.http_responses, 1);
        assert_eq!(usage.successful_responses, 1);
        assert_eq!(usage.unclassified_resources, 2);
        assert_eq!(usage.resources.len(), expected.len());
        for (resource, (kind, digest)) in usage.resources.iter().zip(expected) {
            assert_eq!(resource.kind, kind);
            assert_eq!(resource.id_hash, digest);
            assert_eq!(resource.utc_day, "2026-11-29");
        }
        let safe = serde_json::to_value(usage).unwrap();
        assert_eq!(safe["billingStatus"], "not-reported");
        assert_eq!(safe["basis"], "upstream-response");
        let text = serde_json::to_string(&safe).unwrap();
        for excluded in [
            "\"901\"",
            "\"902\"",
            "\"903\"",
            "\"999\"",
            "90100",
            "invented private text",
            "unclassified fixture",
            "resource-fixture-bearer",
        ] {
            assert!(!text.contains(excluded));
        }
    }
    assert_eq!(transport.calls.load(Ordering::SeqCst), 2);
    server.verify().await;
}

#[tokio::test]
async fn one_truncated_response_is_retryable_without_fabricating_resources_or_retries() {
    for headers in [false, true] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let local_origin = format!("http://{}", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            let (mut connection, _) = listener.accept().await.unwrap();
            let mut request = [0; 1024];
            assert!(connection.read(&mut request).await.unwrap() > 0);
            if headers {
                connection
                    .write_all(
                        b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 128\r\n\r\n{",
                    )
                    .await
                    .unwrap();
            }
        });
        let transport = LoopbackClient::new(local_origin);
        let executor = ReadExecutor::with_client(ApiOrigin::X, transport.clone());
        let report = executor
            .execute_read_bearer_with_diagnostics(
                &ReadPlan::RecentSearch(plan("seed", "fail", Duration::from_secs(3))),
                &Secret::new("resource-fixture-bearer".to_owned()),
                &CancellationToken::new(),
            )
            .await;
        server.await.unwrap();
        assert_eq!(
            report.result,
            Err(if headers {
                RecentSearchError::ResponseBody
            } else {
                RecentSearchError::Transport
            })
        );
        let status = headers.then_some(StatusCode::OK);
        assert_eq!(
            report.failure,
            Some(RetryDiagnostics {
                request_attempts: 1,
                retry_attempts: 0,
                backoff_ms: 0,
                stop_reason: RetryStopReason::RetryDisabled,
                http_status: status,
                retryable: true,
            })
        );
        assert_eq!(
            report.resource_usage,
            Some(ResourceUsage::unclassified(status))
        );
        assert_eq!(transport.calls.load(Ordering::SeqCst), 1);
    }
}

#[tokio::test]
async fn resource_usage_keeps_bounded_responses_and_valid_http_failures_distinct() {
    for (status, body, count) in [
        (
            StatusCode::FORBIDDEN,
            br#"{"detail":"invented"}"#.to_vec(),
            0,
        ),
        (StatusCode::OK, vec![b'x'; 65], 1),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path(RECENT_SEARCH_PATH))
            .respond_with(ResponseTemplate::new(status.as_u16()).set_body_bytes(body))
            .expect(1)
            .mount(&server)
            .await;
        let transport = LoopbackClient::new(server.uri());
        let executor = ReadExecutor::with_client(ApiOrigin::X, transport.clone())
            .with_response_limit(NonZeroU64::new(64).unwrap());
        let report = executor
            .execute_read_bearer_with_diagnostics(
                &ReadPlan::RecentSearch(plan("seed", "fail", Duration::from_secs(3))),
                &Secret::new("resource-fixture-bearer".to_owned()),
                &CancellationToken::new(),
            )
            .await;
        assert_eq!(
            report.result,
            Err(if status.is_success() {
                RecentSearchError::ResponseTooLarge { limit: 64 }
            } else {
                RecentSearchError::ProviderStatus(status)
            })
        );
        let mut expected = ResourceUsage::unclassified(Some(status));
        expected.unclassified_resources = count;
        assert_eq!(report.resource_usage, Some(expected));
        let diagnostics = report.failure.unwrap();
        assert!(!diagnostics.retryable);
        assert_eq!(diagnostics.stop_reason, RetryStopReason::NonRetryable);
        assert_eq!(transport.calls.load(Ordering::SeqCst), 1);
    }
}

#[tokio::test]
async fn plan_deadline_covers_the_response_body_after_headers() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let local_origin = format!("http://{}", listener.local_addr().unwrap());
    let (observed_headers, mut headers_sent) = oneshot::channel();
    let server = tokio::spawn(async move {
        let (mut connection, _) = listener.accept().await.unwrap();
        let mut request = [0; 1024];
        assert!(connection.read(&mut request).await.unwrap() > 0);
        connection
            .write_all(
                b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 128\r\n\r\n{",
            )
            .await
            .unwrap();
        observed_headers.send(()).unwrap();
        std::future::pending::<()>().await;
    });

    let executor =
        RecentSearchExecutor::with_client(ApiOrigin::X, LoopbackClient::new(local_origin));
    let report = executor
        .execute_read_bearer_with_diagnostics(
            &ReadPlan::RecentSearch(plan("seed", "fail", Duration::from_millis(250))),
            &Secret::new("fake-offline-fixture-timeout".to_owned()),
            &CancellationToken::new(),
        )
        .await;
    server.abort();
    assert!(headers_sent.try_recv().is_ok());
    assert_eq!(report.result, Err(RecentSearchError::TimedOut));
    assert_eq!(
        report.failure,
        Some(RetryDiagnostics {
            request_attempts: 1,
            retry_attempts: 0,
            backoff_ms: 0,
            stop_reason: RetryStopReason::RetryDisabled,
            http_status: Some(StatusCode::OK),
            retryable: true,
        })
    );
}
