#![forbid(unsafe_code)]

//! Local provider fixtures and explicitly opted-in live Resend readiness.

use std::time::Duration;

use bytes::Bytes;
use http::{HeaderValue, Method, Request, StatusCode, Uri, header};
use noko_plugin_resend_core::transport::{ExecuteError, Network, execute_read_once_on};
use serde::{Deserialize, de::IgnoredAny};
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header as match_header, method, path, query_param},
};
use zeroize::Zeroizing;

const LIVE_DOMAINS: &str = "https://api.resend.com/domains?limit=1";
const MAX_BODY_BYTES: u64 = 64 * 1024;
const DEADLINE: Duration = Duration::from_secs(15);
const MOCK_KEY: &str = "re_offline_fixture_readiness_key";

#[derive(Debug, PartialEq, Eq)]
enum ProbeError {
    InvalidCredential,
    InvalidRequest,
    TimedOut,
    Transport,
    ResponseBody,
    Status(StatusCode),
    InvalidShape,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum ListObject {
    List,
}

#[derive(Deserialize)]
struct DomainList {
    #[serde(rename = "object")]
    _object: ListObject,
    #[serde(rename = "has_more")]
    _has_more: bool,
    data: Vec<IgnoredAny>,
}

async fn probe_domains(network: Network, uri: Uri, api_key: &str) -> Result<(), ProbeError> {
    if api_key.is_empty() || !api_key.bytes().all(|byte| byte.is_ascii_graphic()) {
        return Err(ProbeError::InvalidCredential);
    }
    let header = Zeroizing::new(format!("Bearer {api_key}"));
    let mut authorization =
        HeaderValue::from_bytes(header.as_bytes()).map_err(|_| ProbeError::InvalidCredential)?;
    authorization.set_sensitive(true);
    drop(header);
    let request = Request::builder()
        .method(Method::GET)
        .uri(uri)
        .header(header::ACCEPT, "application/json")
        .header(header::AUTHORIZATION, authorization)
        .body(Bytes::new())
        .map_err(|_| ProbeError::InvalidRequest)?;
    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    let response = tokio::time::timeout(
        DEADLINE,
        execute_read_once_on(network, request, &cancel, MAX_BODY_BYTES),
    )
    .await
    .map_err(|_| ProbeError::TimedOut)?
    .map_err(|error| match error {
        ExecuteError::ResponseBody => ProbeError::ResponseBody,
        _ => ProbeError::Transport,
    })?;
    if !response.status.is_success() {
        return Err(ProbeError::Status(response.status));
    }
    let list: DomainList =
        serde_json::from_slice(&response.body).map_err(|_| ProbeError::InvalidShape)?;
    if list.data.len() > 1 {
        return Err(ProbeError::InvalidShape);
    }
    Ok(())
}

fn mock_uri(server: &MockServer) -> Uri {
    format!("{}/domains?limit=1", server.uri()).parse().unwrap()
}

#[tokio::test]
async fn offline_domain_readiness_checks_invented_paginated_shape() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/domains"))
        .and(query_param("limit", "1"))
        .and(match_header(
            "authorization",
            "Bearer re_offline_fixture_readiness_key",
        ))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "object": "list",
            "has_more": false,
            "data": [{
                "id": "f001f100-0000-4000-8000-000000000001",
                "name": "resend-readiness-fixture.invalid",
                "status": "verified",
                "created_at": "2000-01-01T00:00:00.000Z",
                "region": "us-east-1",
                "capabilities": {"sending": "enabled", "receiving": "disabled"}
            }]
        })))
        .expect(1)
        .mount(&server)
        .await;

    assert_eq!(
        probe_domains(Network::LoopbackFixture, mock_uri(&server), MOCK_KEY).await,
        Ok(())
    );
}

#[tokio::test]
async fn offline_readiness_never_retries_or_follows_redirects() {
    for status in [307, 429, 503] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/domains"))
            .and(query_param("limit", "1"))
            .respond_with(
                ResponseTemplate::new(status).insert_header("location", "/unrequested-target"),
            )
            .expect(1)
            .mount(&server)
            .await;

        assert_eq!(
            probe_domains(Network::LoopbackFixture, mock_uri(&server), MOCK_KEY).await,
            Err(ProbeError::Status(StatusCode::from_u16(status).unwrap()))
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn offline_readiness_checks_response_shape_and_keeps_body_bounded() {
    for (body, expected) in [
        (
            r#"{"object":"list","has_more":false,"data":[{},{}]}"#.to_owned(),
            ProbeError::InvalidShape,
        ),
        (
            "R".repeat(MAX_BODY_BYTES as usize + 1),
            ProbeError::ResponseBody,
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/domains"))
            .respond_with(ResponseTemplate::new(200).set_body_string(body))
            .expect(1)
            .mount(&server)
            .await;

        assert_eq!(
            probe_domains(Network::LoopbackFixture, mock_uri(&server), MOCK_KEY).await,
            Err(expected)
        );
    }
}

#[tokio::test]
#[ignore = "requires explicit NOKO_TEST_LIVE_RESEND=1 and NOKO_TEST_RESEND_API_KEY"]
async fn live_resend_readiness_smoke() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_RESEND").as_deref() == Ok("1"),
        "live Resend test requires NOKO_TEST_LIVE_RESEND=1"
    );
    let api_key = Zeroizing::new(
        std::env::var("NOKO_TEST_RESEND_API_KEY").unwrap_or_else(|_| {
            panic!("NOKO_TEST_RESEND_API_KEY is required for the opted-in live Resend test")
        }),
    );
    let uri = LIVE_DOMAINS
        .parse()
        .expect("fixed Resend readiness endpoint");
    match probe_domains(Network::Public, uri, api_key.as_str()).await {
        Ok(()) => {}
        Err(ProbeError::InvalidCredential) => {
            panic!("NOKO_TEST_RESEND_API_KEY must contain a nonempty API key");
        }
        Err(ProbeError::Status(status)) => {
            panic!("live Resend readiness returned HTTP {}", status.as_u16());
        }
        Err(ProbeError::InvalidShape) => panic!("live Resend returned an unexpected list shape"),
        Err(_) => panic!("live Resend readiness could not be verified"),
    }
}
