#![forbid(unsafe_code)]

use http::Method;
use noko_plugin_resend_cli::{Operation, Output, run, run_on};
use noko_plugin_resend_core::transport::Network;
use std::{collections::BTreeMap, future::Future};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

async fn run_fixture(
    args: &[String],
    env: &BTreeMap<String, String>,
    operations: &[Operation],
) -> Output {
    run_on(Network::LoopbackFixture, args, env, operations, None).await
}

#[tokio::test]
async fn environment_base_url_cannot_send_the_key_to_loopback() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(200).set_body_raw("{}", "application/json"))
        .mount(&server)
        .await;
    // Only an exact literal loopback mock origin is approved (the documented
    // RESEND_BASE_URL local-mock contract); a loopback host name is not.
    let env = BTreeMap::from([
        (
            "RESEND_BASE_URL".into(),
            server.uri().replace("127.0.0.1", "localhost"),
        ),
        ("RESEND_API_KEY".into(), "placeholder-test-key".into()),
    ]);
    let ops = [Operation {
        name: "domains list",
        method: Method::GET,
        path: "domains",
    }];
    let result = run(&["domains".into(), "list".into()], &env, &ops).await;
    assert_ne!(result.code, 0);
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn executes_operation_and_scrubs_input_key() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/domains/example"))
        .and(header("authorization", "Bearer placeholder-test-key"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_raw(r#"{"object":"domain","id":"example","name":"example.test","status":"verified","note":"placeholder-test-key"}"#, "application/json"),
        )
        .expect(1)
        .mount(&server)
        .await;
    let env = BTreeMap::from([
        ("RESEND_BASE_URL".into(), server.uri()),
        ("RESEND_API_KEY".into(), "placeholder-test-key".into()),
    ]);
    let ops = [Operation {
        name: "domains get",
        method: Method::GET,
        path: "domains/{id}",
    }];
    let result = run_fixture(
        &[
            "domains".into(),
            "get".into(),
            "--id".into(),
            "example".into(),
        ],
        &env,
        &ops,
    )
    .await;
    assert_eq!(result.code, 0);
    let response: serde_json::Value = serde_json::from_str(&result.stdout).unwrap();
    assert_eq!(response["object"], "domain");
    assert_eq!(response["id"], "example");
    assert_eq!(response["name"], "example.test");
    assert_eq!(response["status"], "verified");
    assert!(!result.stdout.contains("placeholder-test-key"));
    assert!(!result.stderr.contains("placeholder-test-key"));
}

// The closure owns both credential lookup and dispatch, so neither occurs until
// the exact opt-in has been checked. This seam is also exercised offline below.
async fn when_live_enabled<F, Fut>(flag: Option<&str>, action: F) -> Option<bool>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = bool>,
{
    if flag != Some("1") {
        return None;
    }
    Some(action().await)
}

#[tokio::test]
async fn live_gate_requires_exact_opt_in() {
    for flag in [
        None,
        Some(""),
        Some("0"),
        Some("true"),
        Some("1 "),
        Some("01"),
    ] {
        assert!(
            when_live_enabled(flag, || async {
                panic!("disabled gate invoked credential lookup or dispatch")
            })
            .await
            .is_none()
        );
    }
    assert_eq!(
        when_live_enabled(Some("1"), || async { true }).await,
        Some(true)
    );
}

#[tokio::test]
async fn domains_list_sends_authorized_bounded_request() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/domains"))
        .and(query_param("limit", "1"))
        .and(header("authorization", "Bearer placeholder-test-key"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "object": "list", "has_more": false,
            "data": [{"id": "example", "name": "example.test", "status": "verified"}]
        })))
        .expect(1)
        .mount(&server)
        .await;
    let env = BTreeMap::from([
        ("RESEND_BASE_URL".into(), server.uri()),
        (
            "NOKO_TEST_RESEND_API_KEY".into(),
            "placeholder-test-key".into(),
        ),
    ]);
    let ops = [Operation {
        name: "domains list",
        method: Method::GET,
        path: "domains?limit=1",
    }];
    let args = [
        "domains",
        "list",
        "--api-key-env",
        "NOKO_TEST_RESEND_API_KEY",
        "--no-kinko",
    ]
    .map(String::from);
    let result = run_fixture(&args, &env, &ops).await;
    assert_eq!(result.code, 0);
    let response: serde_json::Value = serde_json::from_str(&result.stdout).unwrap();
    assert_eq!(response["object"], "list");
    assert_eq!(response["has_more"], false);
    assert_eq!(response["data"][0]["name"], "example.test");
    assert_eq!(response["data"][0]["status"], "verified");
}

// Optional, read-only live smoke using a dedicated test key injected by kinko.
// Do not print the response or attach the output to assertion messages.
#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_RESEND=1 and a dedicated Resend test key"]
async fn live_resend_domains_smoke() {
    let flag = std::env::var("NOKO_TEST_LIVE_RESEND").ok();
    let outcome = when_live_enabled(flag.as_deref(), || async {
        let Some(key) = std::env::var("NOKO_TEST_RESEND_API_KEY")
            .ok()
            .filter(|key| !key.is_empty())
        else {
            return false;
        };
        let env = BTreeMap::from([("NOKO_TEST_RESEND_API_KEY".into(), key)]);
        let ops = [Operation {
            name: "domains list",
            method: Method::GET,
            path: "domains?limit=1",
        }];
        let args = [
            "domains",
            "list",
            "--api-key-env",
            "NOKO_TEST_RESEND_API_KEY",
            "--no-kinko",
        ]
        .map(String::from);
        run(&args, &env, &ops).await.code == 0
    })
    .await;
    let success = outcome.expect("live Resend CLI test requires NOKO_TEST_LIVE_RESEND=1");
    assert!(success, "live Resend smoke failed");
}
