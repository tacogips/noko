//! Loopback and explicitly enabled live checks for single-attempt advertiser metadata.

use std::time::Duration;

use http::Method;
use noko_plugin_tiktok_core::{
    error::TikTokError,
    http::{TikTokExecutor, TikTokRequest},
    retry::Mode,
};
use noko_plugin_tiktok_read::operation_path;
use serde_json::{Value, json};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};
use zeroize::Zeroizing;

async fn read_advertiser(
    executor: &TikTokExecutor,
    advertiser_id: &str,
    token: &str,
) -> Result<Value, TikTokError> {
    let path = operation_path("advertisers.get")?;
    let query = form_urlencoded::Serializer::new(String::new())
        .append_pair("advertiser_ids", &json!([advertiser_id]).to_string())
        .append_pair("fields", "[\"advertiser_id\"]")
        .finish();
    let target = format!("{path}?{query}");
    let (data, _) = executor
        .execute_once(&TikTokRequest {
            method: Method::GET,
            path: &target,
            body: None,
            credential: token,
            additional_secrets: &[],
            mode: Mode::SafeRead,
        })
        .await?;
    Ok(data)
}

fn matches_advertiser(data: &Value, id: &str) -> bool {
    data.get("list").and_then(Value::as_array).is_some_and(|list| {
        matches!(list.as_slice(), [advertiser] if advertiser["advertiser_id"].as_str() == Some(id))
    })
}

#[tokio::test]
async fn single_attempt_advertiser_read_uses_exact_wire_request() {
    let id = "9999000000000000042";
    let token = "fixture-tiktok-advertiser-bearer";
    let request_id = "fixture-tiktok-request";
    let data = json!({"list": [{"advertiser_id": id}]});
    let success = ResponseTemplate::new(200)
        .set_body_json(json!({"code": 0, "message": "OK", "request_id": request_id, "data": data}));
    let unavailable = ResponseTemplate::new(503).set_body_json(
        json!({"code": 50000, "message": "Synthetic temporary outage", "request_id": request_id}),
    );
    for (response, expected_success) in [(success, true), (unavailable, false)] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/advertiser/info/"))
            .and(query_param("advertiser_ids", json!([id]).to_string()))
            .and(query_param("fields", "[\"advertiser_id\"]"))
            .and(header("access-token", token))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        let executor = TikTokExecutor::loopback_for_testing(&server.uri())
            .expect("configure loopback transport");

        let result = read_advertiser(&executor, id, token).await;
        if expected_success {
            let value = result.expect("read fixture advertiser");
            assert!(matches_advertiser(&value, id));
        } else {
            assert!(matches!(result, Err(TikTokError::ProviderFailure { .. })));
        }
        let requests = server.received_requests().await.expect("request log");
        assert_eq!(requests.len(), 1);
        assert!(requests[0].body.is_empty());
        assert!(!requests[0].headers.contains_key("cookie"));
    }
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_TIKTOK=1 and dedicated TikTok test advertiser credentials"]
async fn live_tiktok_advertiser_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_TIKTOK").as_deref() == Ok("1"),
        "live TikTok test requires NOKO_TEST_LIVE_TIKTOK=1"
    );
    let token = std::env::var("NOKO_TEST_TIKTOK_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| panic!("live TikTok test requires NOKO_TEST_TIKTOK_ACCESS_TOKEN"));
    assert!(
        !token.is_empty() && token.bytes().all(|byte| byte.is_ascii_graphic()),
        "NOKO_TEST_TIKTOK_ACCESS_TOKEN must contain a nonempty access token"
    );
    let advertiser = std::env::var("NOKO_TEST_TIKTOK_ADVERTISER_ID")
        .unwrap_or_else(|_| panic!("live TikTok test requires NOKO_TEST_TIKTOK_ADVERTISER_ID"));
    assert!(
        !advertiser.is_empty() && advertiser.bytes().all(|byte| byte.is_ascii_digit()),
        "NOKO_TEST_TIKTOK_ADVERTISER_ID must contain a test advertiser ID"
    );

    let executor = TikTokExecutor::live();
    let result = tokio::time::timeout(
        Duration::from_secs(15),
        read_advertiser(&executor, &advertiser, &token),
    )
    .await
    .unwrap_or_else(|_| panic!("live TikTok advertiser read timed out"));
    let data = match result {
        Ok(data) => data,
        Err(TikTokError::ProviderFailure { .. }) => {
            panic!("live TikTok rejected the advertiser read")
        }
        Err(_) => panic!("live TikTok advertiser read could not be verified"),
    };
    assert!(
        matches_advertiser(&data, &advertiser),
        "live TikTok returned an unexpected advertiser envelope"
    );
}
