use super::*;
fn args(values: &[&str]) -> Vec<String> {
    values.iter().map(|s| (*s).to_owned()).collect()
}
#[test]
fn flag_shaped_values_are_rejected_for_all_valued_options() {
    for flag in [
        "--api-version",
        "--timeout",
        "--poll-interval",
        "--location",
        "--profile",
        "--file",
        "--mime-type",
        "--body",
        "--param",
        "--query",
    ] {
        assert_eq!(
            parse_options(&args(&[flag, "--other"])).err().as_deref(),
            Some("option requires a value"),
            "{flag}"
        );
    }
}
#[test]
fn hosted_profile_selection_is_explicit_and_guarded() {
    let selected = selected_auth_profile(&args(&[
        "revoke",
        "--credential",
        "other",
        "--confirm-credential",
        "other",
    ]))
    .unwrap()
    .unwrap();
    assert_eq!(selected.as_str(), "other");
    assert!(
        selected_auth_profile(&args(&[
            "revoke",
            "--credential",
            "other",
            "--confirm-credential",
            "default"
        ]))
        .is_err()
    );
    assert!(
        selected_auth_profile(&args(&["login", "--profile", "a", "--credential", "b"])).is_err()
    );
}

#[test]
fn rejects_non_pageable_method_before_dispatch() {
    let version = DiscoveryVersion::V1;
    let get = noko_plugin_gocr_core::find_method(version, "projects.locations.operations.get")
        .unwrap()
        .unwrap();
    let list = noko_plugin_gocr_core::find_method(version, "projects.locations.processors.list")
        .unwrap()
        .unwrap();
    assert!(!get.is_pageable());
    assert!(list.is_pageable());
}

#[test]
fn pagination_and_wait_options_are_validated() {
    let options = parse_options(&args(&[
        "--all-pages",
        "--param",
        "field=a",
        "--param",
        "field=b",
    ]))
    .unwrap();
    assert!(options.all_pages);
    assert_eq!(options.params.len(), 2);
    assert!(parse_options(&args(&["--all-pages", "--wait"])).is_err());
    assert!(parse_options(&args(&["--wait", "--timeout", "NaN"])).is_err());
    assert!(parse_options(&args(&["--wait", "--poll-interval", "0"])).is_err());
}

#[test]
fn body_sources_reject_duplicate_and_shared_stdin() {
    assert!(
        parse_options(&args(&[
            "--body",
            "-",
            "--file",
            "-",
            "--mime-type",
            "text/plain"
        ]))
        .is_err()
    );
    assert!(parse_options(&args(&["--body", "a.json", "--body", "b.json"])).is_err());
    assert_eq!(
        parse_options(&args(&["--body", "a.json"]))
            .unwrap()
            .body_source
            .as_deref(),
        Some("a.json")
    );
}

#[test]
fn provider_output_cannot_echo_escaped_token() {
    let output = scrub_output(r#"{"value":"before a\u002fb after"}"#, "a/b").unwrap();
    let decoded: serde_json::Value = serde_json::from_str(&output).unwrap();
    assert!(!decoded.to_string().contains("a/b"));
    assert!(decoded.to_string().contains("[REDACTED]"));
    assert!(scrub_output(r#"{"value":"REDACTED"}"#, "REDACTED").is_err());
}

#[tokio::test]
async fn mocked_provider_response_is_redacted_at_output_boundary() {
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(
            r#"{"value":"before synthetic\u002dtoken after"}"#,
            "application/json",
        ))
        .expect(1)
        .mount(&server)
        .await;
    let authorization = http::HeaderValue::from_static("Bearer synthetic-token");
    let text = send_request(
        Executable::Reader,
        "projects.locations.processors.get",
        &OcrTransport::default(),
        &CancellationToken::new(),
        &http::Method::GET,
        &server.uri(),
        &[],
        "{}",
        &authorization,
        std::time::Duration::from_secs(3),
    )
    .await
    .unwrap();
    let output = scrub_output(&text, "synthetic-token").unwrap();
    assert!(!output.contains("synthetic-token"));
    assert!(output.contains("[REDACTED]"));
}

#[tokio::test]
async fn next_page_request_body_is_sent_with_sorted_keys() {
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(200).set_body_raw("{}", "application/json"))
        .expect(1)
        .mount(&server)
        .await;
    let body = next_page_body(
        r#"{"zone":1,"filter":{"y":[{"d":1,"c":2}],"b":3}}"#,
        "next".into(),
    )
    .unwrap();
    send_request(
        Executable::Reader,
        "projects.locations.processors.dataset.listDocuments",
        &OcrTransport::default(),
        &CancellationToken::new(),
        &http::Method::POST,
        &server.uri(),
        &[],
        &body,
        &http::HeaderValue::from_static("Bearer synthetic-token"),
        std::time::Duration::from_secs(3),
    )
    .await
    .unwrap();
    let sent = server.received_requests().await.unwrap();
    assert_eq!(
        std::str::from_utf8(&sent[0].body).unwrap(),
        r#"{"filter":{"b":3,"y":[{"c":2,"d":1}]},"pageToken":"next","zone":1}"#
    );
    assert!(next_page_body("[]", "next".into()).is_err());
}
