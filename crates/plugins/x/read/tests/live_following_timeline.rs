//! Opt-in endpoint readiness checks using a dedicated X test account.

use std::{sync::Arc, time::Duration};

use bytes::Bytes;
use http::{Method, Request, header};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, PublicIpGuard, RedirectPolicy, read_body};
use noko_plugin_x_core::{auth::encode_request_query, env::Secret};
use serde_json::Value;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_X_FOLLOWING=1 and a dedicated X test account"]
async fn live_x_following_smoke() {
    probe(
        "NOKO_TEST_LIVE_X_FOLLOWING",
        "following",
        &[("max_results", "1"), ("user.fields", "id,name,username")],
    )
    .await;
}

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_X_USER_POSTS=1 and a dedicated X test account"]
async fn live_x_user_posts_smoke() {
    probe(
        "NOKO_TEST_LIVE_X_USER_POSTS",
        "tweets",
        &[
            ("max_results", "5"),
            ("tweet.fields", "attachments,author_id,conversation_id,created_at,entities,in_reply_to_user_id,note_tweet,public_metrics,referenced_tweets"),
            ("expansions", "author_id,attachments.media_keys,referenced_tweets.id"),
            ("media.fields", "alt_text,duration_ms,height,media_key,preview_image_url,type,url,variants,width"),
            ("user.fields", "id,name,username"),
        ],
    )
    .await;
}

async fn probe(flag: &'static str, endpoint: &'static str, query: &[(&str, &str)]) {
    assert!(
        std::env::var(flag).as_deref() == Ok("1"),
        "live X timeline endpoint test requires {flag}=1"
    );
    let token = std::env::var("NOKO_TEST_X_USER_BEARER_TOKEN")
        .map(Secret::new)
        .unwrap_or_else(|_| {
            panic!("live X timeline endpoint test requires NOKO_TEST_X_USER_BEARER_TOKEN")
        });
    assert!(
        !token.expose().is_empty() && token.expose().bytes().all(|byte| byte.is_ascii_graphic()),
        "invalid dedicated X user access token"
    );
    let id = std::env::var("NOKO_TEST_X_TIMELINE_USER_ID").unwrap_or_else(|_| {
        panic!("live X timeline endpoint test requires NOKO_TEST_X_TIMELINE_USER_ID")
    });
    assert!(valid_id(&id), "invalid dedicated X timeline user ID");

    let credential = Zeroizing::new(format!("Bearer {}", token.expose()));
    let mut authorization =
        http::HeaderValue::from_str(&credential).expect("invalid dedicated X user access token");
    authorization.set_sensitive(true);
    let request = Request::builder()
        .method(Method::GET)
        .uri(format!(
            "https://api.x.com/2/users/{id}/{endpoint}?{}",
            encode_request_query(query)
        ))
        .header(header::AUTHORIZATION, authorization)
        .header(header::ACCEPT, "application/json")
        .body(Bytes::new())
        .unwrap_or_else(|_| panic!("invalid fixed X timeline endpoint request"));
    let client = HttpxClient::new(ClientOptions {
        redirect: RedirectPolicy::RefuseRedirects,
        ip_guard: Some(Arc::new(PublicIpGuard)),
        ..ClientOptions::default()
    });
    let cancel = CancellationToken::new();
    let _cancel_on_drop = cancel.clone().drop_guard();
    tokio::time::timeout(Duration::from_secs(15), async {
        let response = client
            .execute(request, &cancel)
            .await
            .unwrap_or_else(|_| panic!("live X timeline endpoint transport failed"));
        assert!(
            response.status().is_success(),
            "live X timeline endpoint returned HTTP {}",
            response.status().as_u16()
        );
        let body = read_body(response, 128 * 1024)
            .await
            .unwrap_or_else(|_| panic!("invalid live X timeline endpoint response body"));
        let payload = serde_json::from_slice::<Value>(&body)
            .unwrap_or_else(|_| panic!("invalid live X timeline endpoint response JSON"));
        let count = payload
            .pointer("/meta/result_count")
            .and_then(Value::as_u64);
        let no_errors = payload
            .get("errors")
            .is_none_or(|errors| errors.as_array().is_some_and(Vec::is_empty));
        let valid_rows = match payload.get("data") {
            Some(Value::Array(rows)) => {
                count.is_none_or(|count| count == rows.len() as u64)
                    && rows
                        .iter()
                        .all(|row| row.get("id").and_then(Value::as_str).is_some_and(valid_id))
            }
            None | Some(Value::Null) => count == Some(0),
            _ => false,
        };
        assert!(
            no_errors && valid_rows,
            "unexpected live X timeline endpoint response shape"
        );
    })
    .await
    .unwrap_or_else(|_| panic!("live X timeline endpoint timed out"));
}

fn valid_id(id: &str) -> bool {
    (1..=19).contains(&id.len()) && id.bytes().all(|byte| byte.is_ascii_digit())
}
