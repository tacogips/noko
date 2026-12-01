#![cfg(unix)]
#[path = "support/catalog_fixture.rs"]
mod catalog_fixture;
use catalog_fixture::CatalogFixture;
use serde_json::{Value, json};

fn workflow(fixture: &CatalogFixture, id: &str, config: Value) {
    fixture.write_workflow("fixture", json!({"id":"fixture","nodes":[{"id":"n","kind":"plugin","pluginId":id,"version":"1","config":config}],"steps":[{"id":"n","nodeId":"n"}]}));
}

#[tokio::test]
async fn progress_publication_survives_reopen() {
    let mut fixture = CatalogFixture::new().allowed_plugins(&["noko/progress-tracker"]);
    workflow(
        &fixture,
        "noko/progress-tracker",
        json!({"mode":"identity-sweep","maximumTurns":2,"event":{"identity":"a","token":"v1","accepted":true,"advanced":true}}),
    );
    let result = fixture
        .launch("fixture", [("n".into(), json!({}))].into())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    let output = fixture.outputs("n")[0].clone();
    assert_eq!(output["count"], 1);
    assert!(output["state"].is_object());
    assert_eq!(output["canContinue"], true);
    assert_eq!(output["excludedIds"], json!(["a"]));
    fixture = fixture.reopen();
    assert_eq!(fixture.outputs("n")[0], output);
    workflow(
        &fixture,
        "noko/progress-tracker",
        json!({"mode":"identity-sweep","maximumTurns":2,"state":output["state"],"event":{"identity":"a","token":"v1","accepted":true,"advanced":true}}),
    );
    assert_eq!(
        fixture
            .launch("fixture", [("n".into(), json!({}))].into())
            .await
            .unwrap()
            .status,
        "completed"
    );
    let resumed = &fixture.outputs("n")[0];
    assert_eq!(resumed["count"], 2);
    assert_eq!(resumed["canContinue"], false);
}

#[tokio::test]
async fn utterance_matching_and_oversize_refusal() {
    let mut fixture = CatalogFixture::new().allowed_plugins(&["noko/utterance-match"]);
    workflow(
        &fixture,
        "noko/utterance-match",
        json!({"options":{"text":"hey turn lights on","wakePhrases":["hey"],"intents":[{"id":"lights","patterns":["lights on"]}]}}),
    );
    let result = fixture
        .launch("fixture", [("n".into(), json!({}))].into())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    let output = &fixture.outputs("n")[0];
    assert_eq!(output["utterance"]["intent"], "lights");
    assert_eq!(output["utterance"]["wake"], true);
    workflow(
        &fixture,
        "noko/utterance-match",
        json!({"options":{"text":"x".repeat(8192),"wakePhrases":["hey"]}}),
    );
    assert_eq!(
        fixture
            .launch("fixture", [("n".into(), json!({}))].into())
            .await
            .unwrap()
            .status,
        "completed"
    );
    workflow(
        &fixture,
        "noko/utterance-match",
        json!({"options":{"text":"x".repeat(8193),"wakePhrases":["hey"]}}),
    );
    let error = fixture
        .launch("fixture", [("n".into(), json!({}))].into())
        .await
        .err()
        .expect("expected execution refusal");
    assert_eq!(error.code, "EXECUTION_FAILED");
    assert!(
        fixture
            .failure_reasons()
            .iter()
            .any(|reason| reason.contains("invalid utterance-match input or configuration"))
    );
}

#[tokio::test]
async fn time_signal_uses_scheduled_instant() {
    let mut fixture = CatalogFixture::new().allowed_plugins(&["noko/time-signal"]);
    workflow(&fixture, "noko/time-signal", json!({"intervalMinutes":5}));
    let result = fixture
        .launch(
            "fixture",
            [(
                "n".into(),
                json!({"scheduledAt":"2025-04-11T12:35:00Z","timezone":"UTC"}),
            )]
            .into(),
        )
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    let output = &fixture.outputs("n")[0];
    assert_eq!(output["scheduledAt"], "2025-04-11T12:35:00.000Z");
    assert_eq!(output["localTime"], "2025-04-11 12:35");
    assert_eq!(output["shouldAnnounce"], true);
}

#[tokio::test]
async fn excluded_ids_are_rejected_without_side_effect() {
    for (id, config, input) in [
        (
            "noko/progress-tracker",
            json!({"mode":"identity-sweep","maximumTurns":2,"event":{"identity":"a","token":"v1","accepted":true,"advanced":true}}),
            json!({}),
        ),
        (
            "noko/utterance-match",
            json!({"options":{"text":"hello","wakePhrases":["hey"]}}),
            json!({}),
        ),
        (
            "noko/time-signal",
            json!({"intervalMinutes":5}),
            json!({"scheduledAt":"2025-04-11T12:35:00Z","timezone":"UTC"}),
        ),
        (
            "noko/public-web",
            json!({"action":"response","url":"https://127.0.0.1/","failureMode":"result"}),
            json!({}),
        ),
        (
            "noko/public-discovery",
            json!({"query":"synthetic","providers":["bing-rss"]}),
            json!({}),
        ),
    ] {
        let mut fixture = CatalogFixture::new().allowed_plugins(&[]);
        workflow(&fixture, id, config.clone());
        let error = fixture
            .launch("fixture", [("n".into(), input.clone())].into())
            .await
            .err()
            .expect("expected denial");
        assert_eq!(error.code, "INVALID_EXECUTION", "{id}: {error:?}");
        assert_eq!(
            error.message, "Workflow failed validation",
            "{id}: {error:?}"
        );
        let count: i64 = fixture
            .store
            .transaction(|tx| {
                tx.connection()
                    .query_row(
                        "SELECT COUNT(*) FROM workflow_runtime_snapshots",
                        [],
                        |row| row.get(0),
                    )
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
            })
            .unwrap();
        assert_eq!(count, 0, "{id}: denied launch persisted a session");
        let mut allowed = CatalogFixture::new().allowed_plugins(&[id]).discovery(
            vec![noko_publicweb::discovery::providers::Provider::Bing],
            None,
        );
        workflow(&allowed, id, config);
        let result = allowed
            .launch_with_ports(
                "fixture",
                [("n".into(), input)].into(),
                FakeFetch::default(),
                catalog_fixture::NoBrowser,
            )
            .await;
        let result =
            result.unwrap_or_else(|error| panic!("{id}: allowed control failed: {error:?}"));
        assert_eq!(result.status, "completed", "{id}");
        let output = &allowed.outputs("n")[0];
        match id {
            "noko/progress-tracker" => assert_eq!(output["count"], 1),
            "noko/utterance-match" => assert_eq!(output["utterance"]["text"], "hello"),
            "noko/time-signal" => assert_eq!(output["scheduledAt"], "2025-04-11T12:35:00.000Z"),
            "noko/public-web" => assert_eq!(output["failure"], "blocked-destination"),
            "noko/public-discovery" => {
                assert_eq!(output["results"][0]["url"], "https://example.com/bing")
            }
            _ => unreachable!(),
        }
    }
}

#[derive(Clone, Default)]
struct FakeFetch {
    count: std::sync::Arc<std::sync::atomic::AtomicUsize>,
    body_limit: std::sync::Arc<std::sync::atomic::AtomicUsize>,
}
impl noko_publicweb::browser::GuardedFetch for FakeFetch {
    fn fetch<'a>(
        &'a self,
        url: &'a str,
        options: &'a noko_publicweb::transport::FetchOptions<'a>,
        _: &'a tokio_util::sync::CancellationToken,
        _: &'a mut noko_publicweb::transport::FetchBudget,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<
                        noko_publicweb::transport::FetchResponse,
                        noko_publicweb::transport::FetchError,
                    >,
                > + Send
                + 'a,
        >,
    > {
        self.count.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        self.body_limit
            .store(options.body_limit, std::sync::atomic::Ordering::SeqCst);
        Box::pin(async move {
            let mut response = noko_publicweb::transport::FetchResponse {
                status: if url.ends_with("/redirect") { 302 } else { 200 },
                url: if url.ends_with("/private") {
                    "https://10.0.0.1/"
                } else {
                    "https://example.test/"
                }
                .into(),
                headers: Default::default(),
                body: if url.contains("bing.com") {
                    br#"<rss version="2.0"><channel><title>Search</title><link>https://example.com/</link><description>Results</description><item><title>result</title><link>https://example.com/bing?utm_source=synthetic</link></item></channel></rss>"#.to_vec()
                } else {
                    b"synthetic".to_vec()
                },
            };
            response
                .headers
                .insert("set-cookie", "secret=synthetic".parse().unwrap());
            response
                .headers
                .insert("content-type", "text/plain".parse().unwrap());
            Ok(response)
        })
    }
}

#[tokio::test]
async fn public_web_refuses_private_and_uses_synthetic_port() {
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    let count = Arc::new(AtomicUsize::new(0));
    let body_limit = Arc::new(AtomicUsize::new(0));
    let fake = FakeFetch {
        count: count.clone(),
        body_limit: body_limit.clone(),
    };
    let mut fixture = CatalogFixture::new().allowed_plugins(&["noko/public-web"]);
    for (url, expected) in [
        ("https://127.0.0.1/", "blocked-destination"),
        ("https://example.test/redirect", "http-302"),
        ("https://example.test/private", "blocked-destination"),
    ] {
        workflow(
            &fixture,
            "noko/public-web",
            json!({"action":"response","url":url,"failureMode":"result"}),
        );
        let result = fixture
            .launch_with_ports(
                "fixture",
                [("n".into(), json!({}))].into(),
                fake.clone(),
                catalog_fixture::NoBrowser,
            )
            .await
            .unwrap();
        assert_eq!(result.status, "completed");
        assert_eq!(
            fixture.outputs("n")[0],
            json!({"ok":false,"failure":expected})
        );
    }
    assert_eq!(count.load(Ordering::SeqCst), 2);
    workflow(
        &fixture,
        "noko/public-web",
        json!({"action":"response","url":"https://example.test/","failureMode":"result","maximumBytes":32}),
    );
    let result = fixture
        .launch_with_ports(
            "fixture",
            [("n".into(), json!({}))].into(),
            fake.clone(),
            catalog_fixture::NoBrowser,
        )
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    let output = &fixture.outputs("n")[0];
    assert_eq!(output["ok"], true);
    assert_eq!(output["bodyBase64"], "c3ludGhldGlj");
    assert!(output["headers"].get("set-cookie").is_none());
    assert!(output.to_string().len() < 1024);
    assert_eq!(count.load(Ordering::SeqCst), 3);
    assert_eq!(body_limit.load(Ordering::SeqCst), 32);
    workflow(
        &fixture,
        "noko/public-web",
        json!({"action":"response","url":"https://127.0.0.1/","failureMode":"result"}),
    );
    let result = fixture
        .launch("fixture", [("n".into(), json!({}))].into())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    assert_eq!(fixture.outputs("n")[0]["failure"], "blocked-destination");
}

#[tokio::test]
async fn public_discovery_positive_and_denial() {
    use std::sync::atomic::Ordering;
    let fake = FakeFetch::default();
    let mut fixture = CatalogFixture::new().allowed_plugins(&["noko/public-discovery"]);
    workflow(
        &fixture,
        "noko/public-discovery",
        json!({"query":"synthetic","providers":["bing-rss"]}),
    );
    let error = fixture
        .launch_with_ports(
            "fixture",
            [("n".into(), json!({}))].into(),
            fake.clone(),
            catalog_fixture::NoBrowser,
        )
        .await
        .err()
        .expect("expected denial");
    assert_eq!(error.code, "EXECUTION_FAILED");
    assert_eq!(error.message, "Workflow execution failed");
    assert_eq!(fake.count.load(Ordering::SeqCst), 0);
    assert!(
        fixture
            .failure_reasons()
            .iter()
            .any(|reason| reason.contains("invalid bounded public discovery configuration"))
    );
    let mut fixture = fixture.discovery(
        vec![noko_publicweb::discovery::providers::Provider::Bing],
        None,
    );
    let result = fixture
        .launch_with_ports(
            "fixture",
            [("n".into(), json!({}))].into(),
            fake.clone(),
            catalog_fixture::NoBrowser,
        )
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    let output = &fixture.outputs("n")[0];
    assert_eq!(output["results"][0]["url"], "https://example.com/bing");
    assert_eq!(output["providers"][0]["accepted"], 1);
    assert_eq!(output["request_budget"], 1);
    assert_eq!(fake.count.load(Ordering::SeqCst), 1);
    assert_eq!(fake.body_limit.load(Ordering::SeqCst), 500_000);
    assert!(!output.to_string().contains("utm_source"));
}
