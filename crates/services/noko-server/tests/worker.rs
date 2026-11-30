use bytes::Bytes;
use http::{HeaderMap, HeaderValue, StatusCode, header};
use http_body_util::BodyExt;
use noko_clock::{Clock, FakeClock};
use noko_distributed::{controller::FileJobController, model::JobRequest};
use noko_flock::LockRegistry;
use noko_graphql::Scope;
use noko_server::{
    AdditionalRequest, AdditionalRoutes, AdmittedRequest, RequestMethod, Route,
    api_keys::{ApiKeyIssue, ApiKeyStore, KeyPurpose},
    worker::{WorkerPolicy, WorkerRoutes},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;

async fn call(routes: &WorkerRoutes, token: &str, value: Value) -> (StatusCode, Value) {
    let mut headers = HeaderMap::new();
    headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json"),
    );
    call_raw(routes, Some(token), headers, Bytes::from(value.to_string())).await
}

async fn call_raw(
    routes: &WorkerRoutes,
    token: Option<&str>,
    headers: HeaderMap,
    body: Bytes,
) -> (StatusCode, Value) {
    let response = routes
        .handle(AdditionalRequest {
            admission: AdmittedRequest {
                method: RequestMethod::Post,
                route: Route::Worker,
                components: vec!["distributed".into(), "v1".into(), "worker".into()],
                body_limit: 2 * 1024 * 1024,
                browser: false,
                bearer: token,
            },
            headers: &headers,
            body,
            peer: "127.0.0.1:1234".parse().unwrap(),
            cancelled: CancellationToken::new(),
        })
        .await
        .unwrap();
    let status = response.status();
    let body = response.into_body().collect().await.unwrap().to_bytes();
    (status, serde_json::from_slice(&body).unwrap())
}

#[tokio::test]
async fn persisted_worker_lifecycle_and_authentication() {
    let temp = tempfile::tempdir().unwrap();
    let clock = Arc::new(FakeClock::new("2026-01-01T00:00:00Z".parse().unwrap()));
    let home = temp.path().canonicalize().unwrap();
    let controller = Arc::new(FileJobController::open(
        home.join("jobs.json"),
        clock.clone(),
        LockRegistry::new(),
    ));
    let keys = Arc::new(ApiKeyStore::new(&home).unwrap());
    let issue = |purpose, worker_id| ApiKeyIssue {
        name: "test".into(),
        purpose,
        worker_id,
        scope: Scope::Operate,
        expires_at: None,
    };
    let worker = keys
        .issue(issue(KeyPurpose::Worker, Some("w1".into())), clock.now())
        .unwrap();
    let client = keys
        .issue(issue(KeyPurpose::Client, None), clock.now())
        .unwrap();
    let outsider = keys
        .issue(issue(KeyPurpose::Worker, Some("w2".into())), clock.now())
        .unwrap();
    let observed = Arc::new(Mutex::new(Vec::new()));
    let captured = observed.clone();
    let routes = WorkerRoutes::new(
        controller.clone(),
        keys,
        clock,
        vec![WorkerPolicy {
            id: "w1".into(),
            groups: BTreeSet::new(),
            max_capacity: 2,
        }],
        30,
    )
    .unwrap()
    .with_observation_sink(Arc::new(move |worker, observation| {
        captured
            .lock()
            .unwrap()
            .push((worker.to_owned(), observation.clone()))
    }));
    assert_eq!(
        call(
            &routes,
            &client.token,
            json!({"operation":"register", "capacity":1})
        )
        .await
        .0,
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        call(
            &routes,
            &outsider.token,
            json!({"operation":"register", "capacity":1})
        )
        .await
        .0,
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        call(
            &routes,
            &worker.token,
            json!({"operation":"register", "capacity":1, "leaseToken":"bad"})
        )
        .await
        .0,
        StatusCode::BAD_REQUEST
    );
    let (status, registered) = call(
        &routes,
        &worker.token,
        json!({"operation":"register", "capacity":1}),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let registration = registered["registration"].clone();
    controller
        .enqueue("job-1", JobRequest::Raw(json!({"kind":"plugin","pluginId":"noko/read","workspace":"work","operationId":"one","input":"hello","preflightPluginTarget":{"kind":"builtIn","canonicalId":"noko/read"}})))
        .await
        .unwrap();
    assert_eq!(
        call(
            &routes,
            &worker.token,
            json!({"operation":"claim", "registration":registration, "environment":{}})
        )
        .await
        .0,
        StatusCode::BAD_REQUEST
    );
    let (status, claimed) = call(
        &routes,
        &worker.token,
        json!({"operation":"claim", "registration":registration, "wireFormat":"nativeRustV1", "capabilities":[], "environment":{"HOME":true}, "addonExecutables":{}, "capabilitiesObservedAt": 788918410.0}),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(claimed["job"]["id"], "job-1");
    assert_eq!(claimed["job"]["payload"]["type"], "raw");
    assert_eq!(claimed["job"]["payload"]["request"]["input"], "hello");
    assert_eq!(
        claimed["job"]["payload"]["request"]["preflightPluginTarget"]["canonicalId"],
        "noko/read"
    );
    assert_eq!(observed.lock().unwrap()[0].0, "w1");
    assert_eq!(observed.lock().unwrap()[1].1["environment"]["HOME"], true);
    assert_eq!(
        observed.lock().unwrap()[1].1["capabilitiesObservedAt"],
        788918400.0
    );
    let lease = claimed["job"]["lease"]["token"].clone();
    assert_eq!(call(&routes, &worker.token, json!({"operation":"renew", "registration":registration, "jobId":"job-1", "leaseToken":lease})).await.0, StatusCode::OK);
    assert_eq!(call(&routes, &worker.token, json!({"operation":"events", "registration":registration, "jobId":"job-1", "leaseToken":lease, "events":[{"sequence":0,"event":{"provider":"test","eventType":"started","isDelta":false,"activity":{"thought":{"text":"hello"}}}}]})).await.0, StatusCode::OK);
    assert_eq!(call(&routes, &worker.token, json!({"operation":"complete", "registration":registration, "jobId":"job-1", "leaseToken":lease, "result":{"outcome":"succeeded","payload":{},"artifacts":[]}})).await.0, StatusCode::OK);
    assert_eq!(call(&routes, &worker.token, json!({"operation":"renew", "registration":registration, "jobId":"job-1", "leaseToken":lease})).await.0, StatusCode::CONFLICT);
    assert_eq!(call(&routes, &worker.token, json!({"operation":"renew", "registration":registration, "jobId":"missing", "leaseToken":lease})).await.0, StatusCode::NOT_FOUND);
    controller
        .enqueue("job-2", JobRequest::Raw(json!({"kind":"plugin","pluginId":"noko/read","workspace":"work","operationId":"two"})))
        .await
        .unwrap();
    let (_, claimed) = call(
        &routes,
        &worker.token,
        json!({"operation":"claim", "registration":registration, "wireFormat":"nativeRustV1"}),
    )
    .await;
    let lease = claimed["job"]["lease"]["token"].clone();
    controller.cancel("job-2").await.unwrap();
    assert_eq!(call(&routes, &worker.token, json!({"operation":"stopped", "registration":registration, "jobId":"job-2", "leaseToken":lease})).await.0, StatusCode::OK);
}

#[tokio::test]
async fn legacy_claim_does_not_lease_an_unconvertible_job() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let clock = Arc::new(FakeClock::new("2026-01-01T00:00:00Z".parse().unwrap()));
    let controller = Arc::new(FileJobController::open(
        home.join("jobs.json"),
        clock.clone(),
        LockRegistry::new(),
    ));
    let keys = Arc::new(ApiKeyStore::new(&home).unwrap());
    let worker = keys
        .issue(
            ApiKeyIssue {
                name: "test".into(),
                purpose: KeyPurpose::Worker,
                worker_id: Some("w1".into()),
                scope: Scope::Operate,
                expires_at: None,
            },
            clock.now(),
        )
        .unwrap();
    let routes = WorkerRoutes::new(
        controller.clone(),
        keys,
        clock,
        vec![WorkerPolicy {
            id: "w1".into(),
            groups: BTreeSet::new(),
            max_capacity: 1,
        }],
        30,
    )
    .unwrap();
    let (status, registered) = call(
        &routes,
        &worker.token,
        json!({"operation":"register", "capacity":1}),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    controller
        .enqueue("job-1", JobRequest::Raw(json!({})))
        .await
        .unwrap();
    let typed: JobRequest = serde_json::from_value(json!({
        "type":"typed", "request": {
            "executionKey":"session/node", "placement":{"target":{},"workspace":"work"},
            "nodeKind":{"kind":"sleep"}, "pluginId":null, "version":null,
            "integrityDigest":null, "input":{"trusted":true}, "exports":[]
        }
    }))
    .unwrap();
    controller.enqueue("job-2", typed).await.unwrap();
    let (status, body) = call(
        &routes,
        &worker.token,
        json!({"operation":"claim", "registration":registered["registration"]}),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(body["job"].is_null());
    assert_eq!(
        controller.list_jobs().await.unwrap()[0].status,
        noko_distributed::model::JobStatus::Queued
    );
    let (status, native) = call(
        &routes, &worker.token,
        json!({"operation":"claim", "registration":registered["registration"], "wireFormat":"nativeRustV1"}),
    ).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(native["job"]["id"], "job-2");
    assert_eq!(
        native["job"]["payload"]["request"]["input"]["trusted"],
        true
    );
    let jobs = controller.list_jobs().await.unwrap();
    assert_eq!(jobs[0].status, noko_distributed::model::JobStatus::Queued);
    assert!(jobs[0].lease.is_none());
}

#[tokio::test]
async fn legacy_swift_addon_claim_preserves_trusted_request() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let clock = Arc::new(FakeClock::new("2026-01-01T00:00:00Z".parse().unwrap()));
    let controller = Arc::new(FileJobController::open(
        home.join("jobs.json"),
        clock.clone(),
        LockRegistry::new(),
    ));
    let keys = Arc::new(ApiKeyStore::new(&home).unwrap());
    let worker = keys
        .issue(
            ApiKeyIssue {
                name: "test".into(),
                purpose: KeyPurpose::Worker,
                worker_id: Some("w1".into()),
                scope: Scope::Operate,
                expires_at: None,
            },
            clock.now(),
        )
        .unwrap();
    let routes = WorkerRoutes::new(
        controller.clone(),
        keys,
        clock,
        vec![WorkerPolicy {
            id: "w1".into(),
            groups: BTreeSet::from(["g1".into()]),
            max_capacity: 1,
        }],
        30,
    )
    .unwrap();
    let (_, registered) = call(
        &routes,
        &worker.token,
        json!({"operation":"register","capacity":1}),
    )
    .await;
    let payload = json!({"invocation":{"addon":{"_0":{"workflowId":"workflow","stepId":"step","nodeId":"node","addon":{"name":"example"},"variables":{},"resolvedInputPayload":{"input":"preserved"},"attachments":{}}}},"workspace":"work","timeoutSeconds":42.0,"exports":["out.txt"]});
    let mut invalid = payload.clone();
    invalid.as_object_mut().unwrap().remove("timeoutSeconds");
    controller
        .enqueue(
            "a-invalid",
            JobRequest::Raw(json!({"target":{},"payload":invalid})),
        )
        .await
        .unwrap();
    controller
        .enqueue(
            "b-other-worker",
            JobRequest::Raw(json!({"target":{"workerId":"w2"},"payload":payload})),
        )
        .await
        .unwrap();
    controller
        .enqueue(
            "c-valid",
            JobRequest::Raw(json!({"target":{"workerId":"w1","group":"g1"},"payload":payload})),
        )
        .await
        .unwrap();
    let (status, claimed) = call(
        &routes,
        &worker.token,
        json!({"operation":"claim","registration":registered["registration"]}),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(claimed["job"]["id"], "c-valid");
    assert_eq!(claimed["job"]["payload"], payload);
    assert_eq!(
        claimed["job"]["target"],
        json!({"workerId":"w1","group":"g1"})
    );
    for job in controller
        .list_jobs()
        .await
        .unwrap()
        .into_iter()
        .filter(|job| job.id != "c-valid")
    {
        assert_eq!(job.status, noko_distributed::model::JobStatus::Queued);
        assert!(job.lease.is_none());
    }
}

#[tokio::test]
async fn request_auth_limits_and_oversized_reply_are_rejected_before_leasing() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let clock = Arc::new(FakeClock::new("2026-01-01T00:00:00Z".parse().unwrap()));
    let controller = Arc::new(FileJobController::open(
        home.join("jobs.json"),
        clock.clone(),
        LockRegistry::new(),
    ));
    let keys = Arc::new(ApiKeyStore::new(&home).unwrap());
    let worker = keys
        .issue(
            ApiKeyIssue {
                name: "test".into(),
                purpose: KeyPurpose::Worker,
                worker_id: Some("w1".into()),
                scope: Scope::Operate,
                expires_at: None,
            },
            clock.now(),
        )
        .unwrap();
    let routes = WorkerRoutes::new(
        controller.clone(),
        keys,
        clock,
        vec![WorkerPolicy {
            id: "w1".into(),
            groups: BTreeSet::new(),
            max_capacity: 1,
        }],
        30,
    )
    .unwrap();
    let mut headers = HeaderMap::new();
    headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json"),
    );
    assert_eq!(
        call_raw(&routes, None, headers.clone(), Bytes::from_static(b"{}"))
            .await
            .0,
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        call_raw(
            &routes,
            Some("invalid"),
            headers.clone(),
            Bytes::from_static(b"{}")
        )
        .await
        .0,
        StatusCode::FORBIDDEN
    );
    let mut origin = headers.clone();
    origin.insert(
        header::ORIGIN,
        HeaderValue::from_static("https://example.test"),
    );
    assert_eq!(
        call_raw(
            &routes,
            Some(&worker.token),
            origin,
            Bytes::from_static(b"{}")
        )
        .await
        .0,
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        call_raw(
            &routes,
            Some(&worker.token),
            headers.clone(),
            Bytes::from(vec![b'x'; 2 * 1024 * 1024 + 1])
        )
        .await
        .0,
        StatusCode::PAYLOAD_TOO_LARGE
    );
    assert_eq!(
        call_raw(
            &routes,
            Some(&worker.token),
            headers,
            Bytes::from_static(b"{")
        )
        .await
        .0,
        StatusCode::BAD_REQUEST
    );
    let capabilities: Vec<_> = (0..9).map(|i| json!({"backend":format!("b{i}"),"source":"test","availability":"available","authentication":"available","requiredEnvironment":{},"failures":[]})).collect();
    assert_eq!(
        call(
            &routes,
            &worker.token,
            json!({"operation":"register","capacity":1,"capabilities":capabilities})
        )
        .await
        .0,
        StatusCode::BAD_REQUEST
    );
    let (_, registered) = call(
        &routes,
        &worker.token,
        json!({"operation":"register","capacity":1}),
    )
    .await;
    assert_eq!(call(&routes, &worker.token, json!({"operation":"claim","registration":registered["registration"],"wireFormat":"unexpected"})).await.0, StatusCode::BAD_REQUEST);
    let id = "x".repeat(2 * 1024 * 1024);
    controller
        .enqueue(
            &id,
            JobRequest::Raw(json!({"pluginId":"noko/read","workspace":"work","operationId":"one"})),
        )
        .await
        .unwrap();
    let (status, body) = call(&routes, &worker.token, json!({"operation":"claim","registration":registered["registration"],"wireFormat":"nativeRustV1"})).await;
    assert_eq!(status, StatusCode::OK);
    assert!(body["job"].is_null());
    let jobs = controller.list_jobs().await.unwrap();
    assert_eq!(jobs[0].status, noko_distributed::model::JobStatus::Queued);
    assert!(jobs[0].lease.is_none());
}
