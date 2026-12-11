#![cfg(feature = "formal-hooks")]

use noko_plugin_gcal_read::CalendarReader;
use serde_json::json;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

#[tokio::test]
async fn typed_free_busy_validates_before_post_and_raw_post_is_denied() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/calendar/v3/freeBusy"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"calendars": {}})))
        .expect(1)
        .mount(&server)
        .await;
    let reader =
        CalendarReader::with_loopback_base_url(&format!("{}/calendar/v3/", server.uri())).unwrap();
    let cancel = CancellationToken::new();
    let valid = json!({"timeMin":"2026-01-01T00:00:00Z", "timeMax":"2026-01-02T00:00:00Z", "items":[{"id":"primary"}]});
    assert!(
        reader
            .free_busy(&json!({}), "synthetic", &cancel)
            .await
            .is_err()
    );
    assert!(
        reader
            .raw_api(
                "POST",
                "/freeBusy",
                "read",
                Some(&valid),
                "synthetic",
                &cancel
            )
            .await
            .is_err()
    );
    assert!(
        reader
            .graphql("{ freeBusy { calendars } }", &valid, "synthetic", &cancel)
            .await
            .is_ok()
    );
}

#[tokio::test]
async fn free_busy_rejects_each_invalid_request_without_dispatch() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/calendar/v3/freeBusy"))
        .respond_with(ResponseTemplate::new(200))
        .expect(0)
        .mount(&server)
        .await;
    let reader =
        CalendarReader::with_loopback_base_url(&format!("{}/calendar/v3/", server.uri())).unwrap();
    let valid = json!({"timeMin":"2026-01-01T00:00:00Z", "timeMax":"2026-01-02T00:00:00Z", "items":[{"id":"primary"}]});
    let mut cases = Vec::new();
    for (key, value) in [
        ("timeMin", json!("2026-01-02T00:00:00Z")),
        ("timeMin", json!("invalid")),
        ("timeMax", json!("invalid")),
        ("items", json!([])),
        ("items", json!(vec![json!({"id":"x"}); 51])),
        ("items", json!([{"id":""}])),
        ("items", json!([{}])),
        ("groupExpansionMax", json!(0)),
        ("groupExpansionMax", json!(101)),
        ("calendarExpansionMax", json!(0)),
        ("calendarExpansionMax", json!(51)),
        ("timeZone", json!("")),
    ] {
        let mut invalid = valid.clone();
        invalid[key] = value;
        cases.push(invalid);
    }
    let mut reversed = valid.clone();
    reversed["timeMin"] = json!("2026-01-03T00:00:00Z");
    cases.push(reversed);
    for invalid in cases {
        assert!(
            reader
                .free_busy(&invalid, "synthetic", &CancellationToken::new())
                .await
                .is_err(),
            "{invalid}"
        );
    }
}
