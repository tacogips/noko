use std::{
    fs::{self, Permissions},
    future::{Ready, ready},
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::Arc,
};

use bytes::Bytes;
use http::{Request, header::AUTHORIZATION};
use hyper::body::Incoming;
use noko_clock::{Clock, SystemClock};
use noko_httpx::{HttpDoer, HttpxClient, HttpxError};
use noko_plugin_x_read::{
    account_me::AccountProfile,
    author_cache::{AuthorCache, AuthorCacheStatus},
    post_lookup::PostLookupPage,
    recent_search::{
        RecentSearchPage,
        execute::{
            ReadOutcome, ResourceUsage, RetryDiagnostics, RetryStopReason, UserMemoryReport,
        },
    },
};

use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

use super::*;
use crate::read_runtime::persist_usage;

async fn no_usage(_: UsageWrite<'_>) -> UsageCacheStatus {
    panic!("usage cache was not requested")
}

fn token() -> Option<Secret> {
    Some(Secret::new("fixture-bearer".to_owned()))
}

fn report(result: Result<ReadOutcome, RecentSearchError>) -> CachedAuthorRead {
    CachedAuthorRead {
        report: result.into(),
        cache_status: None,
        unavailable_count: None,
    }
}

#[tokio::test]
async fn supported_routes_use_the_same_selection_and_request_policies() {
    let cases = [
        (
            json!({"version":"1","operation":"searchPosts","arguments":{"query":"invented"},
                   "usageCache":false,"usageScope":"fixture.reader",
                   "select":{"posts":{"id":true},"pageInfo":{"nextToken":true}}}),
            json!({"searchPosts":{"posts":[{"id":"901"}],"pageInfo":{"nextToken":"opaque+/="}}}),
        ),
        (
            json!({"operation":"posts","arguments":{"ids":["901","901"]},
                   "select":{"posts":{"id":true},"pageInfo":{"nextToken":true}}}),
            json!({"posts":{"posts":[{"id":"901"}],"pageInfo":{"nextToken":null}}}),
        ),
        (
            json!({"queryTemplate":"{ profile: accountMe { screenName: username } }",
                   "userCache":true}),
            json!({"profile":{"screenName":"invented_account"}}),
        ),
    ];
    for (config, expected) in cases {
        let bytes = serde_json::to_vec(&config).unwrap();
        let result = dispatch(
            &bytes[..],
            Duration::from_secs(120),
            token,
            || panic!("host state must not be read on these routes"),
            |plan, auth, state, _| {
                assert_eq!(auth.expose(), "fixture-bearer");
                assert!(state.is_none());
                let (policy, page) = match plan {
                    ReadPlan::RecentSearch(plan) => (
                        plan.policy,
                        ReadPage::RecentSearch(
                            RecentSearchPage::from_provider_payload(json!({
                                "data":[{"id":"901","text":"invented"}],
                                "meta":{"next_token":"opaque+/="}
                            }))
                            .unwrap(),
                        ),
                    ),
                    ReadPlan::PostLookup(plan) => {
                        assert_eq!(plan.request.ids(), ["901"]);
                        (
                            plan.policy,
                            ReadPage::PostLookup(
                                PostLookupPage::from_provider_payload(
                                    json!({"data":[{"id":"901","text":"invented"}]}),
                                    &plan.request,
                                )
                                .unwrap(),
                            ),
                        )
                    }
                    ReadPlan::AccountMe(plan) => (
                        plan.policy,
                        ReadPage::AccountMe(AccountProfile {
                            id: "901".to_owned(),
                            username: "invented_account".to_owned(),
                            name: "Invented Account".to_owned(),
                        }),
                    ),
                    ReadPlan::FollowingTimeline(_) => panic!("timeline uses its own fixture"),
                };
                assert_eq!(policy.retries, 0);
                assert!(policy.timeout <= Duration::from_secs(30));
                assert!(policy.timeout > Duration::from_secs(29));
                ready(report(Ok(ReadOutcome::Page(page))))
            },
            no_usage,
        )
        .await;
        assert_eq!(result.code, 0);
        assert_eq!(result.output, json!({"ok":true,"data":{"data":expected}}));
    }
}

#[tokio::test]
async fn unselected_page_and_host_cache_use_only_safe_public_fields() {
    let result = dispatch(
        &br#"{"operation":"searchPosts","arguments":{"query":"invented"},"userCache":true}"#[..],
        Duration::from_millis(250),
        token,
        || Some(PathBuf::from("/synthetic/host-state")),
        |plan, _, state, _| {
            let ReadPlan::RecentSearch(plan) = plan else {
                panic!("expected the search plan");
            };
            assert!(plan.policy.timeout <= Duration::from_millis(250));
            assert!(!plan.policy.timeout.is_zero());
            assert_eq!(state, Some(PathBuf::from("/synthetic/host-state")));
            let page = RecentSearchPage::from_provider_payload(json!({
                "data":[{"id":"901","text":"invented","rawProviderField":"hidden fixture"}]
            }))
            .unwrap();
            let mut result = report(Ok(ReadOutcome::Page(ReadPage::RecentSearch(page))));
            result.report.user_memory = Some(UserMemoryReport {
                delta: Vec::new(),
                unavailable_count: 2,
            });
            result.cache_status = Some(AuthorCacheStatus::Ok);
            result.unavailable_count = Some(2);
            ready(result)
        },
        no_usage,
    )
    .await;
    assert_eq!(result.code, 0);
    assert_eq!(
        result.output["data"]["data"]["searchPosts"]["posts"],
        json!([{"id":"901","text":"invented"}])
    );
    assert!(result.output["data"]["data"]["searchPosts"]["pageInfo"]["nextToken"].is_null());
    assert_eq!(
        result.output["data"]["extensions"],
        json!({"userCacheStatus":"ok","userMemoryUnavailableCount":2})
    );
}

#[tokio::test]
async fn output_mode_requires_an_observed_attempt_and_preserves_cancellation() {
    let status = "429".parse().unwrap();
    let attempted = RetryDiagnostics {
        request_attempts: 1,
        retry_attempts: 0,
        backoff_ms: 0,
        stop_reason: RetryStopReason::RetryDisabled,
        http_status: None,
        retryable: true,
    };
    let cases = [
        (
            "output",
            Ok(ReadOutcome::ProviderFailure(status)),
            RetryDiagnostics {
                http_status: Some(status),
                ..attempted
            },
            true,
            "RATE_LIMITED",
        ),
        (
            "fail",
            Err(RecentSearchError::ProviderStatus(status)),
            RetryDiagnostics {
                http_status: Some(status),
                ..attempted
            },
            false,
            "RATE_LIMITED",
        ),
        (
            "output",
            Err(RecentSearchError::Transport),
            attempted,
            true,
            "NETWORK_FAILURE",
        ),
        (
            "output",
            Err(RecentSearchError::Transport),
            RetryDiagnostics::not_started(),
            false,
            "NETWORK_FAILURE",
        ),
        (
            "output",
            Err(RecentSearchError::Cancelled),
            attempted,
            false,
            "NETWORK_FAILURE",
        ),
    ];
    for (mode, failure, diagnostics, returns_output, code) in cases {
        let bytes = serde_json::to_vec(&json!({
            "operation":"accountMe","providerFailure":mode
        }))
        .unwrap();
        let resource_usage = ResourceUsage::unclassified(diagnostics.http_status);
        let result = dispatch(
            &bytes[..],
            MAX_TIMEOUT,
            token,
            || panic!("no cache was requested"),
            |_, _, _, _| {
                let mut response = report(failure);
                response.report.failure = Some(diagnostics);
                response.report.resource_usage =
                    (diagnostics.request_attempts > 0).then(|| resource_usage.clone());
                ready(response)
            },
            no_usage,
        )
        .await;
        assert_eq!(result.code == 0, returns_output);
        let fields = if returns_output {
            assert_eq!(result.output["ok"], true);
            assert!(result.output["data"]["data"].is_null());
            let failure = &result.output["data"]["errors"][0];
            assert_eq!(failure["message"], "X provider request failed");
            assert!(failure["extensions"].get("resourceUsage").is_none());
            assert_eq!(
                result.output["data"]["extensions"]["resourceUsage"],
                json!(resource_usage)
            );
            &failure["extensions"]
        } else {
            assert_eq!(result.output["ok"], false);
            assert_eq!(
                result.output["error"]["resourceUsage"],
                json!((diagnostics.request_attempts > 0).then_some(resource_usage))
            );
            &result.output["error"]
        };
        assert_eq!(fields["code"], code);
        assert_eq!(fields["requestAttempts"], diagnostics.request_attempts);
        assert_eq!(fields["retryAttempts"], 0);
    }
}

#[test]
fn config_is_one_json_object_at_or_below_the_byte_limit() {
    let mut document = br#"{"operation":"accountMe"}"#.to_vec();
    document.resize(MAX_INPUT_BYTES, b' ');
    assert!(read_config(&document[..]).is_ok());
    document.push(b' ');
    assert_eq!(
        read_config(&document[..]).err(),
        Some(XErrorCode::ValidationError)
    );
    assert_eq!(
        read_config(&b"{} {}"[..]).err(),
        Some(XErrorCode::ValidationError)
    );
    assert_eq!(
        read_config(&br#"{"operation":"accountMe","variablesTemplate":{}}"#[..]).err(),
        Some(XErrorCode::Unsupported)
    );
}

#[tokio::test]
async fn opted_in_cache_needs_host_owned_path_before_dispatch() {
    let result = dispatch(
        &br#"{"operation":"posts","arguments":{"ids":["901"]},"userCache":true}"#[..],
        MAX_TIMEOUT,
        token,
        || Some(PathBuf::from("relative/test-cache")),
        |_, _, _, _| -> Ready<CachedAuthorRead> { panic!("relative cache path must fail") },
        no_usage,
    )
    .await;
    assert_eq!(result.code, XErrorCode::ValidationError.exit_code());
    assert_eq!(result.output["error"]["requestAttempts"], 0);
}

#[tokio::test]
async fn usage_cache_persists_success_and_failure_without_starting_an_author_cache() {
    let directory = tempfile::tempdir().unwrap();
    let state = directory.path().canonicalize().unwrap();
    fs::set_permissions(&state, Permissions::from_mode(0o700)).unwrap();
    for (provider_failure, status) in [("fail", "200"), ("fail", "429"), ("output", "429")] {
        let input = serde_json::to_vec(&json!({
            "operation":"accountMe", "select":{"id":true}, "userCache":true,
            "usageCache":true, "usageScope":"fixture.reader", "providerFailure":provider_failure
        }))
        .unwrap();
        let status = status.parse().unwrap();
        let usage = ResourceUsage::unclassified(Some(status));
        let succeeded = usage.successful_responses > 0;
        let result = dispatch(
            &input[..],
            MAX_TIMEOUT,
            token,
            || Some(state.clone()),
            |plan, _, user_state, _| {
                assert!(matches!(plan, ReadPlan::AccountMe(_)));
                assert!(user_state.is_none());
                let mut response = if succeeded {
                    report(Ok(ReadOutcome::Page(ReadPage::AccountMe(AccountProfile {
                        id: "901".to_owned(),
                        username: "invented_account".to_owned(),
                        name: "Invented User".to_owned(),
                    }))))
                } else {
                    let mut response = report(Err(RecentSearchError::ProviderStatus(status)));
                    response.report.failure = Some(RetryDiagnostics {
                        request_attempts: 1,
                        retry_attempts: 0,
                        backoff_ms: 0,
                        stop_reason: RetryStopReason::RetryDisabled,
                        http_status: Some(status),
                        retryable: true,
                    });
                    response
                };
                response.report.resource_usage = Some(usage.clone());
                ready(response)
            },
            persist_usage,
        )
        .await;
        let extensions = if succeeded || provider_failure == "output" {
            assert_eq!(result.code, 0);
            assert!(
                result.output["data"]["errors"][0]["extensions"]
                    .get("usageCacheStatus")
                    .is_none()
            );
            &result.output["data"]["extensions"]
        } else {
            assert_eq!(result.code, XErrorCode::RateLimited.exit_code());
            assert_eq!(result.output["error"]["code"], "RATE_LIMITED");
            &result.output["error"]
        };
        assert_eq!(extensions["usageCacheStatus"], "stored");
        assert_eq!(extensions["resourceUsage"], json!(usage));
        assert!(!result.output.to_string().contains("fixture.reader"));
        assert!(!result.output.to_string().contains("fixture-bearer"));
    }
    assert!(fs::read_dir(state).unwrap().next().is_some());
}

#[tokio::test]
async fn usage_write_reuses_the_read_deadline_and_cancellation() {
    let timeout = Duration::from_secs(3);
    let started_before_dispatch = Instant::now();
    let result = dispatch(
        &br#"{"operation":"accountMe","usageCache":true,"providerFailure":"output"}"#[..],
        timeout,
        token,
        || Some(PathBuf::from("/synthetic/host-state")),
        |plan, _, user_state, cancel| {
            let ReadPlan::AccountMe(plan) = plan else {
                panic!("expected accountMe");
            };
            assert!(user_state.is_none());
            assert!(plan.policy.timeout <= timeout);
            cancel.cancel();
            let mut response = report(Err(RecentSearchError::Cancelled));
            response.report.failure = Some(RetryDiagnostics {
                request_attempts: 1,
                ..RetryDiagnostics::not_started()
            });
            response.report.resource_usage = Some(ResourceUsage::unclassified(None));
            ready(response)
        },
        async |write: UsageWrite<'_>| {
            assert!(write.cancel.is_cancelled());
            assert!(write.deadline >= started_before_dispatch + timeout);
            assert!(write.deadline <= Instant::now() + timeout);
            assert_eq!(write.observation.unwrap().http_responses, 0);
            UsageCacheStatus::Unavailable
        },
    )
    .await;
    assert_eq!(result.code, XErrorCode::NetworkFailure.exit_code());
    assert_eq!(result.output["error"]["usageCacheStatus"], "unavailable");
}

#[tokio::test]
async fn no_attempt_failure_does_not_write_usage() {
    let result = dispatch(
        &br#"{"operation":"accountMe","usageCache":true,"providerFailure":"output"}"#[..],
        MAX_TIMEOUT,
        token,
        || Some(PathBuf::from("/synthetic/host-state")),
        |_, _, _, _| ready(report(Err(RecentSearchError::TimedOut))),
        no_usage,
    )
    .await;
    assert_eq!(result.code, XErrorCode::NetworkFailure.exit_code());
    assert_eq!(result.output["error"]["usageCacheStatus"], "unsupported");
    assert!(result.output["error"].get("resourceUsage").is_none());
}

struct TimelineLoopback {
    origin: String,
    client: HttpxClient,
}

impl HttpDoer for TimelineLoopback {
    fn execute<'a>(
        &'a self,
        mut request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<http::Response<Incoming>, HttpxError>> + Send + 'a>>
    {
        assert_eq!(request.uri().scheme_str(), Some("https"));
        assert_eq!(request.uri().host(), Some("api.x.com"));
        assert!(request.headers()[AUTHORIZATION].is_sensitive());
        assert!(request.body().is_empty());
        let target = request.uri().path_and_query().unwrap();
        *request.uri_mut() = format!("{}{target}", self.origin).parse().unwrap();
        self.client.execute(request, cancel)
    }
}

#[tokio::test]
async fn sdk_following_timeline_cold_and_warm_cache_feed_digest_without_extra_requests() {
    let config = br#"{
        "operation":"followingTimeline",
        "arguments":{"maxResults":5,"maxUsers":2,"maxResultsPerUser":5,"includePromoted":false},
        "select":{"posts":{"id":true,"text":true,"createdAt":true,"author":{"username":true},
            "metrics":{"impressionCount":true}},"pageInfo":{"resultCount":true,"nextToken":true}},
        "userCache":true
    }"#;
    let server = MockServer::start().await;
    const BEARER: &str = "test-aggregate-bearer";
    let auth = format!("Bearer {BEARER}");
    for (target, body) in [
        ("/2/users/me", json!({"data":{"id":"800"}})),
        (
            "/2/users/800/following",
            json!({"data":[{"id":"801"},{"id":"802"}],
                                         "meta":{"result_count":2}}),
        ),
    ] {
        Mock::given(method("GET"))
            .and(path(target))
            .and(header("authorization", auth.clone()))
            .respond_with(ResponseTemplate::new(200).set_body_json(body))
            .expect(2)
            .mount(&server)
            .await;
    }
    let private = tempfile::tempdir().unwrap();
    let state = private.path().canonicalize().unwrap();
    fs::set_permissions(&state, Permissions::from_mode(0o700)).unwrap();
    let executor = ReadExecutor::with_client(
        ApiOrigin::X,
        Arc::new(TimelineLoopback {
            origin: server.uri(),
            client: HttpxClient::default(),
        }),
    );
    let mut outputs = Vec::new();
    for cold in [true, false] {
        let mut mocks = Vec::new();
        for (account, post, time, impressions) in [
            ("801", "505", "2024-01-01T01:00:00Z", 7),
            ("802", "506", "2024-01-02T01:00:00Z", 9),
        ] {
            let mut body = json!({
                "data":[{"id":post,"text":"Invented timeline post","created_at":time,
                         "author_id":account,"public_metrics":{"impression_count":impressions},
                         "unknown_field":"discard this fixture"}],
                "meta":{"result_count":1}
            });
            if cold {
                body["includes"] = json!({"users":[{"id":account,"username":"fixture_author","name":"Fixture Author"}]});
            }
            mocks.push(
                Mock::given(method("GET"))
                    .and(path(format!("/2/users/{account}/tweets")))
                    .and(query_param("max_results", "5"))
                    .and(header("authorization", auth.clone()))
                    .respond_with(ResponseTemplate::new(200).set_body_json(body))
                    .expect(1)
                    .mount_as_scoped(&server)
                    .await,
            );
        }
        let output = dispatch(
            &config[..],
            Duration::from_secs(90),
            || Some(Secret::new(BEARER.to_owned())),
            || Some(state.clone()),
            |plan, token, user_state, cancel| {
                let executor = &executor;
                let state = &state;
                async move {
                    assert_eq!(user_state.as_deref(), Some(state.as_path()));
                    let ReadPlan::FollowingTimeline(options) = &plan else {
                        panic!("expected followingTimeline");
                    };
                    assert_eq!(options.policy.retries, 0);
                    assert!(options.policy.timeout <= Duration::from_secs(30));
                    assert!(options.policy.timeout > Duration::from_secs(29));
                    execute_read(executor, &plan, &token, user_state.as_deref(), &cancel).await
                }
            },
            no_usage,
        )
        .await;
        drop(mocks);
        assert_eq!(output.code, 0, "{}", output.output);
        let gateway = output.output["data"].clone();
        assert_eq!(gateway["extensions"]["userCacheStatus"], "ok");
        assert_eq!(gateway["extensions"]["userMemoryUnavailableCount"], 0);
        assert!(gateway["extensions"].get("userMemory").is_none());
        assert_eq!(gateway["extensions"]["resourceUsage"]["httpResponses"], 4);
        assert!(!gateway.to_string().contains("unknown_field"));
        assert_eq!(
            gateway["data"]["followingTimeline"]["pageInfo"]["resultCount"],
            2
        );
        let local = AuthorCache::open(&state)
            .unwrap()
            .load(SystemClock.now())
            .unwrap();
        assert_eq!(local.get("801").unwrap().username(), "fixture_author");
        assert_eq!(local.get("802").unwrap().username(), "fixture_author");
        outputs.push(gateway);
    }
    assert_eq!(outputs[0]["data"], outputs[1]["data"]);
    let requests = server.received_requests().await.unwrap();
    let round = [
        "/2/users/me",
        "/2/users/800/following",
        "/2/users/801/tweets",
        "/2/users/802/tweets",
    ];
    assert_eq!(
        requests
            .iter()
            .map(|request| request.url.path())
            .collect::<Vec<_>>(),
        round.repeat(2)
    );
    let gateway = &outputs[1];

    let digest_config = serde_json::to_vec(&json!({
        "operation":"normalize-fetched-posts",
        "upstream":[
            {"output":{"payload":{"windowStartIso":"2024-01-01T00:00:00Z",
                "requestedAt":"2024-01-01T02:00:00Z","maxPosts":5,"sinceId":"504"}}},
            {"output":{"payload":{"xGateway":{"data":gateway}}}}
        ]
    }))
    .unwrap();
    let digest = crate::digest::run(digest_config.as_slice());
    assert_eq!(digest.code, 0, "{}", digest.output);
    let selected = &digest.output["data"]["selectedPosts"];
    assert_eq!(selected.as_array().unwrap().len(), 1);
    assert_eq!(selected[0]["id"], "505");
    assert_eq!(
        selected[0]["postUrl"],
        "https://x.com/fixture_author/status/505"
    );
    assert_eq!(
        selected[0]["metrics"]["impressionCount"].as_f64(),
        Some(7.0)
    );
    assert_eq!(digest.output["data"]["maxFetchedPostId"], "506");
}

#[tokio::test]
async fn sdk_following_timeline_attempted_failure_is_static_and_caches_wire_observations() {
    let config = br#"{"operation":"followingTimeline","providerFailure":"output",
        "usageCache":true,"usageScope":"fixture.aggregate","userCache":true}"#;
    let root = tempfile::tempdir().unwrap();
    let state = root.path().canonicalize().unwrap();
    fs::set_permissions(&state, Permissions::from_mode(0o700)).unwrap();
    let result = dispatch(
        &config[..],
        Duration::from_secs(3),
        token,
        || Some(state.clone()),
        |plan, _, user_state, _| {
            assert!(matches!(plan, ReadPlan::FollowingTimeline(_)));
            assert_eq!(user_state.as_deref(), Some(state.as_path()));
            let status = "429".parse().unwrap();
            let mut observations = ResourceUsage::unclassified(Some(status));
            observations.http_responses = 3;
            observations.successful_responses = 2;
            let mut read = report(Ok(ReadOutcome::ProviderFailure(status)));
            read.report.resource_usage = Some(observations);
            read.report.failure = Some(RetryDiagnostics {
                request_attempts: 3,
                retry_attempts: 0,
                backoff_ms: 0,
                stop_reason: RetryStopReason::RetryDisabled,
                http_status: Some(status),
                retryable: true,
            });
            ready(read)
        },
        persist_usage,
    )
    .await;
    assert_eq!(result.code, 0);
    let output = &result.output["data"];
    assert!(output["data"].is_null());
    let diagnostics = &output["errors"][0];
    assert_eq!(diagnostics["message"], "X provider request failed");
    assert_eq!(diagnostics["extensions"]["code"], "RATE_LIMITED");
    assert_eq!(diagnostics["extensions"]["requestAttempts"], 3);
    assert_eq!(diagnostics["extensions"]["retryAttempts"], 0);
    let extensions = &output["extensions"];
    assert_eq!(extensions["usageCacheStatus"], "stored");
    assert!(extensions.get("userCacheStatus").is_none());
    assert_eq!(extensions["resourceUsage"]["httpResponses"], 3);
    assert_eq!(extensions["resourceUsage"]["successfulResponses"], 2);
    assert!(diagnostics["extensions"].get("resourceUsage").is_none());
    assert!(fs::read_dir(state).unwrap().next().is_some());
}

#[tokio::test]
async fn sdk_following_timeline_author_cache_requires_host_state_before_transport() {
    let result = dispatch(
        &br#"{"operation":"followingTimeline","userCache":true}"#[..],
        Duration::from_secs(3),
        token,
        || None,
        |_, _, _, _| -> Ready<CachedAuthorRead> {
            panic!("cache opt-in without host state must not execute the timeline")
        },
        no_usage,
    )
    .await;
    assert_eq!(result.code, XErrorCode::ValidationError.exit_code());
    assert_eq!(result.output["error"]["requestAttempts"], 0);
}
