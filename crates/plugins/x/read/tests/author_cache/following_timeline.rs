//! Durable author-memory behavior across following timeline reads.

use std::{sync::Arc, time::Duration};

use http::StatusCode;
use noko_clock::FakeClock;
use noko_httpx::HttpxClient;
use noko_plugin_x_core::env::Secret;
use noko_plugin_x_read::{
    author_cache::{AuthorCacheStatus, execute_cached_read, execute_cached_read_deferred},
    graphql_read::Projection,
    recent_search::execute::{
        ApiOrigin, ReadExecutor, ReadOutcome, ReadPage, RecentSearchError, RetryDiagnostics,
    },
    sdk_reader::ReadPlan,
};
use serde_json::{Value, json};
use tokio::{sync::Notify, time::timeout};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, Request, ResponseTemplate,
    matchers::{method, path, query_param},
};

use super::{
    EARLY, LATER, LOCK, Loopback, SNAPSHOT, fixture_dir, fs, hold_exclusive, instant, open,
};

const ACCOUNT: &str = "/2/users/me";
const FOLLOWING: &str = "/2/users/7001/following";
const FIRST_TIMELINE: &str = "/2/users/8101/tweets";
const SECOND_TIMELINE: &str = "/2/users/8102/tweets";

fn executor(server: &MockServer) -> ReadExecutor {
    ReadExecutor::with_client(
        ApiOrigin::X,
        Arc::new(Loopback {
            local_origin: server.uri(),
            client: HttpxClient::default(),
        }),
    )
}

fn plan(budget: Duration) -> ReadPlan {
    Projection::plan(
        "{ followingTimeline(maxResults: 5, maxUsers: 2, maxResultsPerUser: 5) {
            posts { id author { id username name } } } }",
        budget,
    )
    .unwrap()
    .0
}

async fn mount_prefix(server: &MockServer, ids: &[&str]) {
    Mock::given(method("GET"))
        .and(path(ACCOUNT))
        .and(query_param("user.fields", "id"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":{"id":"7001"}})))
        .expect(1)
        .mount(server)
        .await;
    let users: Vec<_> = ids.iter().map(|id| json!({"id":id})).collect();
    Mock::given(method("GET"))
        .and(path(FOLLOWING))
        .and(query_param("max_results", "2"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data":users,"meta":{"result_count":users.len()}
        })))
        .expect(1)
        .mount(server)
        .await;
}

fn timeline_body(include_users: bool) -> Value {
    let mut body = json!({
        "data":[
            {"id":"9201","text":"invented linked row","author_id":"6101","created_at":"2024-01-01T01:00:00Z"},
            {"id":"9202","text":"invented unresolved row","author_id":"6102","created_at":"2024-01-01T00:01:00Z"}
        ],
        "meta":{"result_count":2}
    });
    if include_users {
        body["includes"] = json!({"users":[{"id":"6101","username":"fixture_tl",
            "name":"Invented Timeline Author"}]});
    }
    body
}

async fn mount_first(server: &MockServer, include_users: bool) {
    Mock::given(method("GET"))
        .and(path(FIRST_TIMELINE))
        .and(query_param("max_results", "5"))
        .and(query_param("user.fields", "id,name,username"))
        .respond_with(ResponseTemplate::new(200).set_body_json(timeline_body(include_users)))
        .expect(1)
        .mount(server)
        .await;
}

async fn assert_requests(server: &MockServer, expected: &[&str]) {
    let requests = server.received_requests().await.unwrap();
    let targets: Vec<_> = requests.iter().map(|request| request.url.path()).collect();
    assert_eq!(targets, expected);
    server.verify().await;
}

#[tokio::test]
async fn cold_and_warm_timeline_share_authors_without_supplemental_dispatch_or_delta() {
    let (_temp, state) = fixture_dir();
    let token = Secret::new("invented-durable-timeline-bearer".to_owned());
    let plan = plan(Duration::from_secs(3));
    for (cold, now) in [(true, EARLY), (false, LATER)] {
        let server = MockServer::start().await;
        mount_prefix(&server, &["8101"]).await;
        mount_first(&server, cold).await;
        let result = execute_cached_read(
            &state,
            &executor(&server),
            &plan,
            &token,
            &CancellationToken::new(),
            &FakeClock::new(instant(now)),
        )
        .await;
        assert!(result.report.user_memory.is_none());
        assert_eq!(result.cache_status, Some(AuthorCacheStatus::Ok));
        assert_eq!(result.unavailable_count, Some(1));
        assert_eq!(result.report.resource_usage.unwrap().http_responses, 3);
        let ReadOutcome::Page(ReadPage::FollowingTimeline(page)) = result.report.result.unwrap()
        else {
            panic!("expected a following timeline page");
        };
        assert_eq!(page.posts[0]["author"]["username"], "fixture_tl");
        assert_eq!(page.posts[0]["author"]["name"], "Invented Timeline Author");
        assert!(page.posts[1]["author"].is_null());
        assert_requests(&server, &[ACCOUNT, FOLLOWING, FIRST_TIMELINE]).await;
    }
    let cache = open(&state).load(instant(LATER)).unwrap();
    assert_eq!(cache.get("6101").unwrap().username(), "fixture_tl");
    assert!(cache.get("6102").is_none());
}

#[tokio::test]
async fn failed_or_cancelled_timeline_discards_authors_from_completed_earlier_pages() {
    #[derive(Clone, Copy)]
    enum End {
        Malformed,
        Denied,
        Cancelled,
    }

    for end in [End::Malformed, End::Denied, End::Cancelled] {
        let (_temp, state) = fixture_dir();
        let snapshot = state.join(SNAPSHOT);
        let original = if matches!(end, End::Cancelled) {
            None
        } else {
            open(&state)
                .merge_json(
                    r#"[{"id":"6000","username":"fixture_prior"}]"#,
                    instant(EARLY),
                )
                .unwrap();
            Some(fs::read(&snapshot).unwrap())
        };
        let cancel = CancellationToken::new();
        let stage_reached = Arc::new(Notify::new());
        let observed = Arc::clone(&stage_reached);
        let server = MockServer::start().await;
        mount_prefix(&server, &["8101", "8102"]).await;
        mount_first(&server, true).await;
        Mock::given(method("GET"))
            .and(path(SECOND_TIMELINE))
            .respond_with(move |_: &Request| {
                observed.notify_one();
                match end {
                    End::Cancelled => ResponseTemplate::new(200)
                        .set_body_json(json!({"data":[],"meta":{"result_count":0}}))
                        .set_delay(Duration::from_secs(3)),
                    End::Malformed => ResponseTemplate::new(200).set_body_json(json!({
                        "data":[{"id":false}],"meta":{"result_count":1}
                    })),
                    End::Denied => ResponseTemplate::new(403)
                        .set_body_json(json!({"detail":"invented denial"})),
                }
            })
            .expect(1)
            .mount(&server)
            .await;

        let executor = executor(&server);
        let plan = plan(Duration::from_secs(3));
        let clock = FakeClock::new(instant(LATER));
        let token = Secret::new("invented-durable-timeline-bearer".to_owned());
        let read = execute_cached_read_deferred(&state, &executor, &plan, &token, &cancel, &clock);
        let result = if matches!(end, End::Cancelled) {
            let (read, ()) = tokio::join!(read, async {
                timeout(Duration::from_secs(2), stage_reached.notified())
                    .await
                    .unwrap();
                cancel.cancel();
            });
            read
        } else {
            read.await
        };
        match end {
            End::Malformed => assert!(matches!(
                result.report.result,
                Err(RecentSearchError::InvalidPayload(_))
            )),
            End::Denied => assert_eq!(
                result.report.result,
                Err(RecentSearchError::ProviderStatus(StatusCode::FORBIDDEN))
            ),
            End::Cancelled => assert_eq!(result.report.result, Err(RecentSearchError::Cancelled)),
        }
        assert!(result.pending_write.is_none());
        assert!(result.report.user_memory.is_none());
        if let Some(original) = original {
            assert_eq!(fs::read(&snapshot).unwrap(), original);
        } else {
            assert!(!snapshot.exists());
        }
        assert_requests(
            &server,
            &[ACCOUNT, FOLLOWING, FIRST_TIMELINE, SECOND_TIMELINE],
        )
        .await;
    }
}

#[tokio::test]
async fn timeline_preload_obeys_its_deadline_before_provider_dispatch() {
    let (_temp, state) = fixture_dir();
    open(&state).load(instant(EARLY)).unwrap();
    assert!(state.join(LOCK).is_file());
    let held = hold_exclusive(&state);
    let server = MockServer::start().await;
    let result = timeout(
        Duration::from_secs(1),
        execute_cached_read_deferred(
            &state,
            &executor(&server),
            &plan(Duration::from_millis(70)),
            &Secret::new("invented-durable-timeline-bearer".to_owned()),
            &CancellationToken::new(),
            &FakeClock::new(instant(EARLY)),
        ),
    )
    .await
    .unwrap();
    drop(held);

    assert_eq!(result.report.result, Err(RecentSearchError::TimedOut));
    assert_eq!(result.report.failure, Some(RetryDiagnostics::not_started()));
    assert!(result.report.user_memory.is_none());
    assert!(result.pending_write.is_none());
    assert_requests(&server, &[]).await;
}

#[tokio::test]
async fn blocked_timeline_merge_preserves_paid_page_and_cannot_write_late() {
    let (_temp, state) = fixture_dir();
    let server = MockServer::start().await;
    mount_prefix(&server, &["8101"]).await;
    mount_first(&server, true).await;
    let result = execute_cached_read_deferred(
        &state,
        &executor(&server),
        &plan(Duration::from_millis(350)),
        &Secret::new("invented-durable-timeline-bearer".to_owned()),
        &CancellationToken::new(),
        &FakeClock::new(instant(EARLY)),
    )
    .await;
    assert!(matches!(
        result.report.result,
        Ok(ReadOutcome::Page(ReadPage::FollowingTimeline(_)))
    ));
    assert_eq!(result.report.resource_usage.unwrap().http_responses, 3);
    let held = hold_exclusive(&state);
    let status = timeout(
        Duration::from_secs(1),
        result
            .pending_write
            .expect("cold timeline learned one author")
            .finish(),
    )
    .await
    .unwrap();
    assert_eq!(status, AuthorCacheStatus::WriteUnavailable);
    drop(held);
    tokio::time::sleep(Duration::from_millis(35)).await;
    assert!(!state.join(SNAPSHOT).exists());
    assert_requests(&server, &[ACCOUNT, FOLLOWING, FIRST_TIMELINE]).await;
}
