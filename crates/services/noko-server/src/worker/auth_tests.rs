use std::{
    future::{Future, pending},
    path::PathBuf,
    pin::Pin,
    sync::{
        Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

use axum::body::Bytes;
use http::HeaderMap;
use http_body_util::BodyExt;
use noko_clock::InstantUtc;
use noko_flock::{LockFile, LockMode, LockRegistry};
use noko_graphql::Scope;
use tokio::{
    sync::{Notify, oneshot},
    time::timeout,
};

use super::*;
use crate::{AdmittedRequest, RequestMethod, api_keys::ApiKeyIssue};

const WAIT: Duration = Duration::from_secs(2);

struct ObservingClock {
    instant: Mutex<InstantUtc>,
    calls: AtomicUsize,
    entered: Notify,
}

impl Clock for ObservingClock {
    fn now(&self) -> InstantUtc {
        let sampled = *self.instant.lock().unwrap();
        self.calls.fetch_add(1, Ordering::SeqCst);
        self.entered.notify_one();
        sampled
    }

    fn sleep(&self, _: Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(pending())
    }

    fn sleep_until(&self, _: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>> {
        Box::pin(pending())
    }
}

struct Fixture {
    _temp: tempfile::TempDir,
    home: PathBuf,
    clock: Arc<ObservingClock>,
    routes: WorkerRoutes,
    token: Zeroizing<String>,
}

impl Fixture {
    fn new() -> Self {
        Self::with_expiry(None)
    }

    fn with_expiry(expires_at: Option<InstantUtc>) -> Self {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let instant = "2026-01-01T00:00:00Z".parse().unwrap();
        let clock = Arc::new(ObservingClock {
            instant: Mutex::new(instant),
            calls: AtomicUsize::new(0),
            entered: Notify::new(),
        });
        let keys = Arc::new(ApiKeyStore::new(&home).unwrap());
        let token = keys
            .issue(
                ApiKeyIssue {
                    name: "Worker verification fixture".into(),
                    purpose: KeyPurpose::Worker,
                    worker_id: Some("fixture".into()),
                    scope: Scope::Operate,
                    expires_at,
                },
                instant,
            )
            .unwrap()
            .token;
        let controller = Arc::new(FileJobController::open(
            home.join("jobs.json"),
            clock.clone(),
            LockRegistry::new(),
        ));
        let mut routes = WorkerRoutes::new(
            controller,
            keys,
            clock.clone(),
            vec![WorkerPolicy {
                id: "fixture".into(),
                groups: BTreeSet::new(),
                max_capacity: 1,
            }],
            30,
        )
        .unwrap();
        assert_eq!(
            routes.credential_checks.available_permits(),
            WORKER_CREDENTIAL_CHECKS
        );
        routes.credential_checks = Arc::new(Semaphore::new(1));
        Self {
            _temp: temp,
            home,
            clock,
            routes,
            token,
        }
    }

    async fn register(&self, cancelled: CancellationToken) -> Response {
        let mut headers = HeaderMap::new();
        headers.insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static("application/json"),
        );
        self.routes
            .handle(AdditionalRequest {
                admission: AdmittedRequest {
                    method: RequestMethod::Post,
                    route: Route::Worker,
                    components: vec!["distributed".into(), "v1".into(), "worker".into()],
                    body_limit: LIMIT,
                    browser: false,
                    bearer: Some(&self.token),
                },
                headers: &headers,
                body: Bytes::from_static(br#"{"operation":"register","capacity":1}"#),
                peer: "127.0.0.1:1234".parse().unwrap(),
                cancelled,
            })
            .await
            .unwrap()
    }

    async fn slot_released(&self) {
        let permit = timeout(WAIT, self.routes.credential_checks.acquire())
            .await
            .unwrap()
            .unwrap();
        drop(permit);
    }
}

async fn assert_unavailable(response: Response) {
    assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
    let body = response.into_body().collect().await.unwrap().to_bytes();
    assert_eq!(body, br#"{"error":"controller_unavailable"}"#.as_slice());
}

#[tokio::test]
async fn cancelled_worker_request_keeps_started_check_admitted_until_store_unlocks() {
    let fixture = Fixture::new();
    let lock = LockFile::open(&fixture.home.join(".noko/nokoapp/api-auth/api-keys.lock")).unwrap();
    lock.lock(LockMode::Exclusive).unwrap();
    let cancel = CancellationToken::new();
    let mut first = Box::pin(fixture.register(cancel.clone()));

    timeout(WAIT, async {
        tokio::select! {
            _ = &mut first => panic!("held store lock did not stall the worker credential check"),
            () = fixture.clock.entered.notified() => {},
        }
    })
    .await
    .unwrap();
    assert!(timeout(Duration::from_millis(5), &mut first).await.is_err());
    cancel.cancel();
    assert_unavailable(timeout(WAIT, first).await.unwrap()).await;
    assert_eq!(fixture.routes.credential_checks.available_permits(), 0);

    for _ in 0..4 {
        let overloaded = timeout(WAIT, fixture.register(CancellationToken::new()))
            .await
            .unwrap();
        assert_unavailable(overloaded).await;
    }
    assert_eq!(fixture.clock.calls.load(Ordering::SeqCst), 1);

    drop(lock);
    fixture.slot_released().await;
    let recovered = timeout(WAIT, fixture.register(CancellationToken::new()))
        .await
        .unwrap();
    assert_eq!(recovered.status(), StatusCode::OK);
}

#[test]
fn dropping_a_worker_route_aborts_queued_check_before_store_access() {
    tokio::runtime::Builder::new_current_thread()
        .enable_time()
        .max_blocking_threads(1)
        .build()
        .unwrap()
        .block_on(async {
            let fixture = Fixture::new();
            let (running, entered) = oneshot::channel();
            let (release, blocked) = oneshot::channel();
            let blocker = tokio::task::spawn_blocking(move || {
                running.send(()).unwrap();
                let _ = blocked.blocking_recv();
            });
            timeout(WAIT, entered).await.unwrap().unwrap();
            let mut first = Box::pin(fixture.register(CancellationToken::new()));
            tokio::select! {
                biased;
                _ = &mut first => panic!("credential check was not queued"),
                () = tokio::task::yield_now() => {},
            }
            assert_eq!(fixture.routes.credential_checks.available_permits(), 0);
            assert_eq!(fixture.clock.calls.load(Ordering::SeqCst), 0);
            drop(first);

            release.send(()).unwrap();
            timeout(WAIT, blocker).await.unwrap().unwrap();
            fixture.slot_released().await;
            assert_eq!(fixture.clock.calls.load(Ordering::SeqCst), 0);
            let recovered = timeout(WAIT, fixture.register(CancellationToken::new()))
                .await
                .unwrap();
            assert_eq!(recovered.status(), StatusCode::OK);
        });
}

#[tokio::test]
async fn worker_key_expiring_while_store_is_locked_cannot_register() {
    let expiry = "2026-01-01T00:00:01Z".parse().unwrap();
    let mut fixture = Fixture::with_expiry(Some(expiry));
    let lock = LockFile::open(&fixture.home.join(".noko/nokoapp/api-auth/api-keys.lock")).unwrap();
    lock.lock(LockMode::Exclusive).unwrap();
    let mut register = Box::pin(fixture.register(CancellationToken::new()));

    timeout(WAIT, async {
        tokio::select! {
            _ = &mut register => panic!("held store lock did not stall the worker credential check"),
            () = fixture.clock.entered.notified() => {},
        }
    })
    .await
    .unwrap();
    assert!(
        timeout(Duration::from_millis(5), &mut register)
            .await
            .is_err()
    );
    *fixture.clock.instant.lock().unwrap() = expiry;
    drop(lock);

    let response = timeout(WAIT, register).await.unwrap();
    assert_eq!(response.status(), StatusCode::FORBIDDEN);
    assert_eq!(response.headers()[header::CACHE_CONTROL], "no-store");
    let body = response.into_body().collect().await.unwrap().to_bytes();
    assert_eq!(body, br#"{"error":"unauthorized_worker"}"#.as_slice());
    assert!(!fixture.home.join("jobs.json").exists());

    fixture.token = fixture
        .routes
        .keys
        .issue(
            ApiKeyIssue {
                name: "Fresh worker fixture".into(),
                purpose: KeyPurpose::Worker,
                worker_id: Some("fixture".into()),
                scope: Scope::Operate,
                expires_at: Some("2026-01-01T00:00:02Z".parse().unwrap()),
            },
            expiry,
        )
        .unwrap()
        .token;
    let response = timeout(WAIT, fixture.register(CancellationToken::new()))
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    assert!(fixture.home.join("jobs.json").is_file());
}
