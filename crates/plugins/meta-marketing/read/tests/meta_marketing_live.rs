use std::time::Duration;

use noko_plugin_meta_core::{ApiVersion, GraphPath, GraphQuery};
use noko_plugin_meta_read::transport::get_once_with_query;
use serde_json::Value;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

#[tokio::test]
#[ignore = "requires NOKO_TEST_LIVE_META_MARKETING=1 and a dedicated test access token"]
async fn live_meta_marketing_ad_accounts_readiness() {
    assert!(
        std::env::var("NOKO_TEST_LIVE_META_MARKETING").as_deref() == Ok("1"),
        "live Meta Marketing test requires NOKO_TEST_LIVE_META_MARKETING=1"
    );
    let token = std::env::var("NOKO_TEST_META_MARKETING_ACCESS_TOKEN")
        .map(Zeroizing::new)
        .unwrap_or_else(|_| {
            panic!("live Meta Marketing test requires NOKO_TEST_META_MARKETING_ACCESS_TOKEN")
        });
    assert!(
        !token.trim().is_empty(),
        "live Meta Marketing test requires NOKO_TEST_META_MARKETING_ACCESS_TOKEN"
    );

    let version = ApiVersion::parse("v25.0").expect("invalid Meta Marketing test route");
    let path = GraphPath::parse("me/adaccounts").expect("invalid Meta Marketing test route");
    let query = GraphQuery::parse("fields=id&limit=1").expect("invalid Meta Marketing test query");
    let cancel = CancellationToken::new();
    let Ok(Ok((status, body))) = tokio::time::timeout(
        Duration::from_secs(10),
        get_once_with_query(&version, &path, &query, &token, &cancel),
    )
    .await
    else {
        panic!("Meta Marketing readiness request failed");
    };
    assert!(
        status.is_success(),
        "Meta Marketing readiness status was not successful"
    );
    let Ok(response) = serde_json::from_slice::<Value>(&body) else {
        panic!("Meta Marketing readiness response has an invalid shape");
    };
    assert!(
        response
            .get("data")
            .and_then(Value::as_array)
            .is_some_and(|items| {
                items.len() <= 1
                    && items.iter().all(|item| {
                        item.get("id")
                            .and_then(Value::as_str)
                            .and_then(|id| id.strip_prefix("act_"))
                            .is_some_and(|id| {
                                !id.is_empty()
                                    && id.len() <= 64
                                    && id.bytes().all(|byte| byte.is_ascii_digit())
                            })
                    })
            }),
        "Meta Marketing readiness response has an invalid shape"
    );
}
