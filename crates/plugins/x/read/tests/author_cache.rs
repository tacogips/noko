//! Tests for the host-owned X author cache using invented metadata.

#![cfg(unix)]

#[path = "author_cache/following_timeline.rs"]
mod following_timeline;

use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
    sync::{Arc, Barrier},
    thread,
};

use noko_clock::InstantUtc;
use noko_plugin_x_core::memory::UserMetadata;
use noko_plugin_x_read::author_cache::{AuthorCache, AuthorCacheError};

const SNAPSHOT: &str = "x-gateway-users-v1.json";
const LOCK: &str = "x-gateway-users-v1.lock";
const EARLY: &str = "2024-01-01T00:00:00Z";
const LATER: &str = "2024-01-02T00:00:00Z";

fn instant(text: &str) -> InstantUtc {
    text.parse().expect("invented fixture time")
}

fn fixture_dir() -> (tempfile::TempDir, PathBuf) {
    let temp = tempfile::tempdir().expect("private temporary state");
    let path = temp.path().canonicalize().expect("fixture absolute path");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
    (temp, path)
}

fn user(id: &str, username: &str, name: Option<String>) -> UserMetadata {
    UserMetadata::new(id.to_owned(), username.to_owned(), name).expect("invented user metadata")
}

fn open(path: &Path) -> AuthorCache {
    AuthorCache::open(path).expect("open private fixture cache")
}

fn hold_exclusive(path: &Path) -> noko_flock::LockFile {
    let file = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(path.join(LOCK))
        .unwrap();
    let lock = noko_flock::LockFile::from_file(file);
    assert!(lock.try_lock(noko_flock::LockMode::Exclusive).unwrap());
    lock
}

#[test]
fn a_reopened_store_loads_fresh_rows_and_does_not_renew_their_ttl() {
    let (_temp, path) = fixture_dir();
    let first = open(&path);
    assert_eq!(first.load(instant(EARLY)).unwrap().entries().len(), 0);
    first
        .merge_json(r#"[{"id":"101","username":"fixture_one"}]"#, instant(EARLY))
        .unwrap();

    let second = open(&path);
    assert_eq!(
        second
            .load(instant(LATER))
            .unwrap()
            .get("101")
            .unwrap()
            .username(),
        "fixture_one"
    );
    second
        .merge(&[user("102", "fixture_two", None)], instant(LATER))
        .unwrap();
    let early = first.load(instant("2024-01-30T23:59:59Z")).unwrap();
    assert_eq!(early.entries().len(), 2);
    assert!(early.delta().next().is_none());
    let expired = first.load(instant("2024-01-31T00:00:00Z")).unwrap();
    assert!(expired.get("101").is_none());
    assert!(expired.get("102").is_some());

    for leaf in [SNAPSHOT, LOCK] {
        assert_eq!(
            fs::metadata(path.join(leaf)).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
}

#[test]
fn independent_contending_writers_do_not_lose_rows_or_overwrite_newer_observations() {
    let (_temp, path) = fixture_dir();
    let start = Arc::new(Barrier::new(8));
    thread::scope(|scope| {
        for index in 0..8 {
            let root = &path;
            let start = Arc::clone(&start);
            scope.spawn(move || {
                let cache = open(root);
                let id = (101 + index).to_string();
                let username = format!("writer_{index}");
                let timestamp = if index == 5 {
                    instant(LATER)
                } else {
                    instant(EARLY)
                };
                start.wait();
                cache
                    .merge(
                        &[user(&id, &username, None), user("500", &username, None)],
                        timestamp,
                    )
                    .unwrap();
            });
        }
    });
    let memory = open(&path).load(instant(LATER)).unwrap();
    assert_eq!(memory.entries().len(), 9);
    assert_eq!(memory.get("500").unwrap().username(), "writer_5");
}

#[test]
fn malformed_or_unbounded_input_cannot_replace_existing_state() {
    let (_temp, path) = fixture_dir();
    let cache = open(&path);
    cache
        .merge(&[user("101", "existing", None)], instant(EARLY))
        .unwrap();
    let leaf = path.join(SNAPSHOT);
    let valid = fs::read(&leaf).unwrap();
    for invalid in [
        r#"[{"id":"102","username":"fixture_good"},{"id":"103","username":"bad-handle"}]"#,
        r#"[{"id":"102","username":"valid","name":null}]"#,
        r#"[{"id":"102","username":"valid","extra":"fixture_not_for_output"}]"#,
    ] {
        let error = cache.merge_json(invalid, instant(LATER)).unwrap_err();
        assert_eq!(error, AuthorCacheError::InvalidDelta);
        assert!(!error.to_string().contains("fixture_not_for_output"));
        assert_eq!(fs::read(&leaf).unwrap(), valid);
    }

    let large_name = "\0".repeat(512);
    let delta: Vec<_> = (1..270)
        .map(|id| user(&id.to_string(), "sink", Some(large_name.clone())))
        .collect();
    assert_eq!(
        cache.merge(&delta, instant(LATER)),
        Err(AuthorCacheError::InvalidDelta)
    );
    assert_eq!(fs::read(&leaf).unwrap(), valid);

    let corrupted = b"[{\"user\":{\"id\":\"101\"}}]";
    fs::write(&leaf, corrupted).unwrap();
    assert!(matches!(
        cache.load(instant(LATER)),
        Err(AuthorCacheError::InvalidSnapshot)
    ));
    assert_eq!(
        cache.merge(&[user("102", "valid", None)], instant(LATER)),
        Err(AuthorCacheError::InvalidSnapshot)
    );
    assert_eq!(fs::read(&leaf).unwrap(), corrupted);
}

#[test]
fn capacity_keeps_the_most_recent_rows_within_the_private_snapshot_limit() {
    let (_temp, path) = fixture_dir();
    let cache = open(&path);
    let large_name = "\0".repeat(512);
    let earlier: Vec<_> = (1..201)
        .map(|id| user(&id.to_string(), "older", Some(large_name.clone())))
        .collect();
    cache.merge(&earlier, instant(EARLY)).unwrap();
    cache
        .merge(&[user("999", "recent", Some(large_name))], instant(LATER))
        .unwrap();
    let memory = cache.load(instant(LATER)).unwrap();
    assert!(memory.get("999").is_some());
    assert!(memory.get("1").is_none());
    assert!(memory.entries().len() < 201);
    assert!(fs::metadata(path.join(SNAPSHOT)).unwrap().len() <= 512 * 1024);
}

#[test]
fn private_root_and_snapshot_never_follow_links_or_accept_permissive_modes() {
    let (_temp, path) = fixture_dir();
    let (_outside, external) = fixture_dir();
    let root_link = path.join("alias");
    symlink(&external, &root_link).unwrap();
    assert!(matches!(
        AuthorCache::open(&root_link),
        Err(AuthorCacheError::Unavailable)
    ));
    assert!(matches!(
        AuthorCache::open(Path::new(".")),
        Err(AuthorCacheError::Unavailable)
    ));
    fs::set_permissions(&external, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(matches!(
        AuthorCache::open(&external),
        Err(AuthorCacheError::Unavailable)
    ));

    let cache = open(&path);
    let outside = external.join("fixture-file");
    fs::write(&outside, b"fixture outside snapshot").unwrap();
    fs::set_permissions(&outside, fs::Permissions::from_mode(0o600)).unwrap();
    let leaf = path.join(SNAPSHOT);
    symlink(&outside, &leaf).unwrap();
    assert_eq!(
        cache.merge(&[user("101", "valid", None)], instant(LATER)),
        Err(AuthorCacheError::Unavailable)
    );
    assert_eq!(fs::read(&outside).unwrap(), b"fixture outside snapshot");
    fs::remove_file(&leaf).unwrap();
    fs::hard_link(&outside, &leaf).unwrap();
    assert!(matches!(
        cache.load(instant(LATER)),
        Err(AuthorCacheError::Unavailable)
    ));
    fs::remove_file(&leaf).unwrap();

    let lock = path.join(LOCK);
    fs::remove_file(&lock).unwrap();
    symlink(&outside, &lock).unwrap();
    assert!(matches!(
        cache.load(instant(LATER)),
        Err(AuthorCacheError::Unavailable)
    ));
}

struct Loopback {
    local_origin: String,
    client: noko_httpx::HttpxClient,
}

impl noko_httpx::HttpDoer for Loopback {
    fn execute<'a>(
        &'a self,
        mut request: http::Request<bytes::Bytes>,
        cancel: &'a tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<http::Response<hyper::body::Incoming>, noko_httpx::HttpxError>,
                > + Send
                + 'a,
        >,
    > {
        assert_eq!(request.uri().host(), Some("api.x.com"));
        assert_eq!(request.uri().scheme_str(), Some("https"));
        let resource = request.uri().path_and_query().expect("fixture resource");
        *request.uri_mut() = format!("{}{resource}", self.local_origin).parse().unwrap();
        self.client.execute(request, cancel)
    }
}

#[tokio::test]
async fn two_isolated_typed_reads_reuse_durable_authors_without_returning_the_delta() {
    use noko_clock::FakeClock;
    use noko_plugin_x_core::env::Secret;
    use noko_plugin_x_read::{
        author_cache::{AuthorCacheStatus, execute_cached_read},
        recent_search::execute::{ApiOrigin, ReadExecutor, ReadOutcome},
        sdk_reader::{PlannedRead, plan_read},
    };
    use serde_json::json;
    use tokio_util::sync::CancellationToken;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{header, method, path, query_param},
    };

    let (_temp, state_path) = fixture_dir();
    let server = MockServer::start().await;
    let token = "fixture-durable-memory-bearer";
    Mock::given(method("GET"))
        .and(path("/2/tweets"))
        .and(header("authorization", format!("Bearer {token}")))
        .and(query_param("tweet.fields", "author_id"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data": [{"id":"7001","author_id":"123"}]
        })))
        .expect(2)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/2/users"))
        .and(header("authorization", format!("Bearer {token}")))
        .and(query_param("ids", "123"))
        .and(query_param("user.fields", "id,name,username"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data": [{"id":"123","username":"fixture_author","name":"Invented Author"}]
        })))
        .expect(1)
        .mount(&server)
        .await;

    for (fetched_at, response_count) in [(EARLY, 2), (LATER, 1)] {
        let config = json!({
            "operation":"posts",
            "arguments":{"ids":["7001"]},
            "select":{"posts":{"id":true,"author":{"username":true}}}
        });
        let timeout = std::time::Duration::from_secs(3);
        let PlannedRead { plan, projection } = plan_read(&config, timeout, timeout)
            .unwrap()
            .expect("supported SDK operation");
        let executor = ReadExecutor::with_client(
            ApiOrigin::X,
            Arc::new(Loopback {
                client: noko_httpx::HttpxClient::default(),
                local_origin: server.uri(),
            }),
        );
        let result = execute_cached_read(
            &state_path,
            &executor,
            &plan,
            &Secret::new(token.to_owned()),
            &CancellationToken::new(),
            &FakeClock::new(instant(fetched_at)),
        )
        .await;
        assert_eq!(result.cache_status, Some(AuthorCacheStatus::Ok));
        assert_eq!(result.unavailable_count, Some(0));
        assert!(result.report.user_memory.is_none());
        let ReadOutcome::Page(page) = result.report.result.unwrap() else {
            panic!("expected a page from invented provider");
        };
        assert_eq!(
            projection
                .expect("structured selection")
                .project(page)
                .unwrap(),
            json!({"data":{"posts":{"posts":[{"id":"7001","author":{"username":"fixture_author"}}]}}})
        );
        assert_eq!(
            result.report.resource_usage.unwrap().http_responses,
            response_count
        );
    }
    assert_eq!(
        open(&state_path)
            .load(instant(LATER))
            .unwrap()
            .get("123")
            .unwrap()
            .name(),
        Some("Invented Author")
    );
    let requests = server.received_requests().await.unwrap();
    let targets: Vec<_> = requests.iter().map(|request| request.url.path()).collect();
    assert_eq!(targets, ["/2/tweets", "/2/users", "/2/tweets"]);
    server.verify().await;
}

#[tokio::test]
async fn an_unavailable_store_does_not_change_a_successful_typed_read() {
    use noko_clock::FakeClock;
    use noko_plugin_x_core::env::Secret;
    use noko_plugin_x_read::{
        author_cache::{AuthorCacheStatus, execute_cached_read},
        graphql_read::Projection,
        recent_search::execute::{ApiOrigin, ReadExecutor, ReadOutcome},
    };
    use serde_json::json;
    use tokio_util::sync::CancellationToken;
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::path};

    let (_temp, state_path) = fixture_dir();
    let snapshot = state_path.join(SNAPSHOT);
    fs::write(&snapshot, b"broken record").unwrap();
    fs::set_permissions(&snapshot, fs::Permissions::from_mode(0o600)).unwrap();
    let server = MockServer::start().await;
    Mock::given(path("/2/tweets"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data": [{"id":"7001","author_id":"123"}]
        })))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(path("/2/users"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "data": [{"id":"123","username":"fixture_author"}]
        })))
        .expect(1)
        .mount(&server)
        .await;
    let executor = ReadExecutor::with_client(
        ApiOrigin::X,
        Arc::new(Loopback {
            client: noko_httpx::HttpxClient::default(),
            local_origin: server.uri(),
        }),
    );
    let (plan, _) = Projection::plan(
        r#"{ posts(ids:["7001"]) { posts { id author { username } } } }"#,
        std::time::Duration::from_secs(3),
    )
    .unwrap();
    let result = execute_cached_read(
        &state_path,
        &executor,
        &plan,
        &Secret::new("fixture-durable-memory-bearer".to_owned()),
        &CancellationToken::new(),
        &FakeClock::new(instant(EARLY)),
    )
    .await;
    assert!(matches!(result.report.result, Ok(ReadOutcome::Page(_))));
    assert_eq!(
        result.cache_status,
        Some(AuthorCacheStatus::WriteUnavailable)
    );
    assert_eq!(result.unavailable_count, Some(0));
    assert!(result.report.user_memory.is_none());
    assert_eq!(fs::read(snapshot).unwrap(), b"broken record");
    assert_eq!(server.received_requests().await.unwrap().len(), 2);
}

#[tokio::test]
async fn contended_preload_expiry_or_cancellation_never_dispatches() {
    use std::time::Duration;

    use noko_clock::FakeClock;
    use noko_plugin_x_core::env::Secret;
    use noko_plugin_x_read::{
        author_cache::execute_cached_read,
        graphql_read::Projection,
        recent_search::execute::{ApiOrigin, ReadExecutor, RecentSearchError, RetryDiagnostics},
    };
    use tokio::time::{sleep, timeout};
    use tokio_util::sync::CancellationToken;
    use wiremock::MockServer;

    for (budget, cancel_after, expected) in [
        (Duration::from_millis(90), None, RecentSearchError::TimedOut),
        (
            Duration::from_secs(3),
            Some(Duration::from_millis(40)),
            RecentSearchError::Cancelled,
        ),
        (
            Duration::from_secs(3),
            Some(Duration::ZERO),
            RecentSearchError::Cancelled,
        ),
    ] {
        let (_temp, state) = fixture_dir();
        open(&state).load(instant(EARLY)).unwrap();
        let held = hold_exclusive(&state);
        let server = MockServer::start().await;
        let executor = ReadExecutor::with_client(
            ApiOrigin::X,
            Arc::new(Loopback {
                client: noko_httpx::HttpxClient::default(),
                local_origin: server.uri(),
            }),
        );
        let (plan, _) =
            Projection::plan(r#"{ posts(ids:["7001"]) { posts { id } } }"#, budget).unwrap();
        let cancel = CancellationToken::new();
        if let Some(delay) = cancel_after {
            if delay.is_zero() {
                cancel.cancel();
            } else {
                let cancel = cancel.clone();
                tokio::spawn(async move {
                    sleep(delay).await;
                    cancel.cancel();
                });
            }
        }

        let read = timeout(
            Duration::from_millis(600),
            execute_cached_read(
                &state,
                &executor,
                &plan,
                &Secret::new("fixture-deadline-token".to_owned()),
                &cancel,
                &FakeClock::new(instant(EARLY)),
            ),
        )
        .await;
        drop(held);
        let read = read.expect("held preload must respect the read budget");
        assert_eq!(read.report.result, Err(expected));
        assert_eq!(read.report.failure, Some(RetryDiagnostics::not_started()));
        assert!(read.report.resource_usage.is_none());
        assert!(read.cache_status.is_none());
        assert!(read.unavailable_count.is_none());
        assert!(server.received_requests().await.unwrap().is_empty());
    }
}

#[tokio::test]
async fn completed_preload_charges_the_provider_deadline() {
    use std::time::Duration;

    use noko_clock::FakeClock;
    use noko_plugin_x_core::env::Secret;
    use noko_plugin_x_read::{
        author_cache::execute_cached_read,
        graphql_read::Projection,
        recent_search::execute::{ApiOrigin, ReadExecutor, RecentSearchError},
    };
    use serde_json::json;
    use tokio::time::sleep;
    use tokio_util::sync::CancellationToken;
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::path};

    let (_temp, state) = fixture_dir();
    open(&state).load(instant(EARLY)).unwrap();
    let held = hold_exclusive(&state);
    let server = MockServer::start().await;
    Mock::given(path("/2/tweets"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(json!({"data":[{"id":"7001"}]}))
                .set_delay(Duration::from_millis(500)),
        )
        .expect(1)
        .mount(&server)
        .await;
    let executor = ReadExecutor::with_client(
        ApiOrigin::X,
        Arc::new(Loopback {
            client: noko_httpx::HttpxClient::default(),
            local_origin: server.uri(),
        }),
    );
    let (plan, _) = Projection::plan(
        r#"{ posts(ids:["7001"]) { posts { id } } }"#,
        Duration::from_millis(750),
    )
    .unwrap();
    let release = tokio::spawn(async move {
        sleep(Duration::from_millis(500)).await;
        drop(held);
    });
    let read = execute_cached_read(
        &state,
        &executor,
        &plan,
        &Secret::new("fixture-deadline-token".to_owned()),
        &CancellationToken::new(),
        &FakeClock::new(instant(EARLY)),
    )
    .await;
    release.await.unwrap();
    assert_eq!(read.report.result, Err(RecentSearchError::TimedOut));
    assert_eq!(read.report.failure.unwrap().request_attempts, 1);
    assert_eq!(read.report.resource_usage.unwrap().http_responses, 0);
    server.verify().await;
}

#[tokio::test]
async fn contended_merge_keeps_paid_data_and_does_not_start_a_late_write() {
    use std::{sync::Mutex, time::Duration};

    use noko_clock::FakeClock;
    use noko_plugin_x_core::env::Secret;
    use noko_plugin_x_read::{
        author_cache::{AuthorCacheStatus, execute_cached_read},
        graphql_read::Projection,
        recent_search::execute::{ApiOrigin, ReadExecutor, ReadOutcome},
    };
    use serde_json::json;
    use tokio::time::{sleep, timeout};
    use tokio_util::sync::CancellationToken;
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::path};

    let (_temp, state) = fixture_dir();
    open(&state).load(instant(EARLY)).unwrap();
    let held = Arc::new(Mutex::new(None));
    let server = MockServer::start().await;
    Mock::given(path("/2/tweets"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(json!({"data":[{"id":"7001","author_id":"123"}]})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let merge_lock = Arc::clone(&held);
    let lock_path = state.clone();
    Mock::given(path("/2/users"))
        .respond_with(move |_: &wiremock::Request| {
            *merge_lock.lock().unwrap() = Some(hold_exclusive(&lock_path));
            ResponseTemplate::new(200)
                .set_body_json(json!({"data":[{"id":"123","username":"fixture_author"}]}))
        })
        .expect(1)
        .mount(&server)
        .await;
    let executor = ReadExecutor::with_client(
        ApiOrigin::X,
        Arc::new(Loopback {
            client: noko_httpx::HttpxClient::default(),
            local_origin: server.uri(),
        }),
    );
    let (plan, projection) = Projection::plan(
        r#"{ posts(ids:["7001"]) { posts { id author { username } } } }"#,
        Duration::from_millis(600),
    )
    .unwrap();
    let result = timeout(
        Duration::from_millis(1200),
        execute_cached_read(
            &state,
            &executor,
            &plan,
            &Secret::new("fixture-deadline-token".to_owned()),
            &CancellationToken::new(),
            &FakeClock::new(instant(EARLY)),
        ),
    )
    .await;
    let held = held
        .lock()
        .unwrap()
        .take()
        .expect("provider response acquired the merge lock");
    drop(held);
    let read = result.expect("cache write wait must respect the read budget");
    assert_eq!(read.cache_status, Some(AuthorCacheStatus::WriteUnavailable));
    assert!(read.report.failure.is_none());
    assert_eq!(read.report.resource_usage.unwrap().http_responses, 2);
    let ReadOutcome::Page(page) = read.report.result.unwrap() else {
        panic!("expected paid provider data")
    };
    assert_eq!(
        projection.project(page).unwrap(),
        json!({"data":{"posts":{"posts":[{"id":"7001","author":{"username":"fixture_author"}}]}}})
    );
    sleep(Duration::from_millis(35)).await;
    assert!(
        open(&state)
            .load(instant(EARLY))
            .unwrap()
            .get("123")
            .is_none()
    );
    server.verify().await;
}
