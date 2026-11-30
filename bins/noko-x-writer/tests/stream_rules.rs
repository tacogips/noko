use serde_json::{Value, json};
use std::process::{Command, Output};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, header, method, path, query_param},
};

fn invoke(
    server: &MockServer,
    document: &str,
    app: Option<&str>,
    user: Option<&str>,
    flag: Option<&str>,
) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"));
    command
        .args(["graphql", "query", document, "--retry", "3"])
        .env_remove("X_GW_APP_TOKEN")
        .env_remove("X_GW_TOKEN")
        .env("NOKO_X_API_BASE_URL", server.uri());
    if let Some(token) = app {
        command.env("X_GW_APP_TOKEN", token);
    }
    if let Some(token) = user {
        command.env("X_GW_TOKEN", token);
    }
    if let Some(token) = flag {
        command.args(["--token", token]);
    }
    command.output().unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn sends_one_combined_request_and_projects_nested_fields() {
    let server = MockServer::start().await;
    Mock::given(method("POST")).and(path("/2/tweets/search/stream/rules"))
        .and(query_param("dry_run", "true")).and(query_param("delete_all", "false"))
        .and(header("authorization", "Bearer app-token"))
        .and(body_json(json!({"add":[{"value":"cats","tag":"t"}],"delete":{"ids":["1"]}})))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":[{"id":"2","value":"cats","tag":"t","extra":1}],"meta":{"result_count":1,"sent":"now","summary":{"created":1,"not_created":2}},"errors":[{"title":"issue","status":400}]})))
        .expect(1).mount(&server).await;
    let doc = r#"mutation { updateStreamRules(addJSON: "[{\"value\":\"cats\",\"tag\":\"t\"}]", deleteJSON: "{\"ids\":[\"1\"]}", dryRun: true, deleteAll: false) { rules { id tag } pageInfo { resultCount nextToken } sent summary { created notCreated } errors { title status } } }"#;
    let out = invoke(&server, doc, Some("app-token"), Some("user-token"), None);
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let value: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(
        value["data"]["data"]["updateStreamRules"],
        json!({"rules":[{"id":"2","tag":"t"}],"pageInfo":{"resultCount":1,"nextToken":null},"sent":"now","summary":{"created":1,"notCreated":2},"errors":[{"title":"issue","status":400}]})
    );
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn token_flag_and_user_fallback_and_delete_dispatch() {
    for (app, user, flag, expected) in [
        (Some("app"), Some("user"), Some("explicit"), "explicit"),
        (None, Some("user"), None, "user"),
        (Some("  app  "), Some("user"), None, "app"),
        (Some("   "), Some("  user  "), None, "user"),
        (Some("app"), Some("user"), Some("  explicit  "), "explicit"),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/2/tweets/search/stream/rules"))
            .and(header("authorization", format!("Bearer {expected}")))
            .and(body_json(json!({"delete":{"ids":["1"]}})))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(json!({"meta":{"summary":{"deleted":1}}})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let out = invoke(
            &server,
            r#"mutation { updateStreamRules(deleteJSON: "{\"ids\":[\"1\"]}") { rules { id } summary { deleted } } }"#,
            app,
            user,
            flag,
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        let value: Value = serde_json::from_slice(&out.stdout).unwrap();
        assert_eq!(
            value["data"]["data"]["updateStreamRules"],
            json!({"rules":[],"summary":{"deleted":1}})
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn malformed_or_missing_credentials_never_reach_network() {
    let server = MockServer::start().await;
    let valid = r#"mutation { updateStreamRules(addJSON: "[]") { rules { id } } }"#;
    assert_eq!(
        invoke(&server, valid, None, None, None).status.code(),
        Some(3)
    );
    assert_eq!(
        invoke(&server, valid, Some("app"), Some("user"), Some("   "))
            .status
            .code(),
        Some(3)
    );
    for doc in [
        r#"mutation { updateStreamRules(addJSON: "5") { rules { id } } }"#,
        r#"mutation { updateStreamRules(addJSON: "no") { rules { id } } }"#,
        r#"mutation { updateStreamRules(dryRun: true) { rules { id } } }"#,
        r#"mutation { updateStreamRules(addJSON: "[]") { rules { wrong } } }"#,
        r#"mutation { updateStreamRules(deleteJSON: "{\"ids\":[\"1\"]}", dryRun: null) { rules { id } } }"#,
        r#"mutation { updateStreamRules(deleteJSON: "{\"ids\":[\"1\"]}", bogusArgument: null) { rules { id } } }"#,
        r#"mutation { updateStreamRules(deleteJSON: "{\"ids\":[\"1\"]}", addJSON: null) { rules { id } } }"#,
    ] {
        let out = invoke(&server, doc, Some("app"), None, None);
        assert_eq!(out.status.code(), Some(2), "{doc}");
        let error: Value = serde_json::from_slice(&out.stderr).unwrap();
        assert_eq!(error["error"]["code"], "VALIDATION_ERROR", "{doc}");
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn variables_and_delete_all_are_sent_once_on_provider_error() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/2/tweets/search/stream/rules"))
        .and(query_param("delete_all", "true"))
        .and(query_param("dry_run", "false"))
        .and(body_json(json!({"add":[]})))
        .respond_with(ResponseTemplate::new(500).set_body_json(json!({})))
        .expect(1)
        .mount(&server)
        .await;
    let document = json!({"query":"mutation R($add: String, $all: Boolean, $dry: Boolean) { updateStreamRules(addJSON: $add, deleteAll: $all, dryRun: $dry) { rules { id } } }", "variables":{"add":"[]","all":true,"dry":false}}).to_string();
    let out = invoke(&server, &document, Some("app"), None, None);
    assert_eq!(out.status.code(), Some(9));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn summary_counts_follow_reference_conversion() {
    for (summary, expected) in [
        (
            json!({"created":"not a number", "other":1}),
            json!({"created":0}),
        ),
        (json!({"created":"2"}), json!({"created":2})),
        (json!({"other":1}), Value::Null),
        (json!({"created":null}), json!({"created":0})),
        (json!({"created":2.9}), json!({"created":2})),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/2/tweets/search/stream/rules"))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(json!({"meta":{"summary":summary}})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let out = invoke(
            &server,
            r#"mutation { updateStreamRules(addJSON: "[]") { summary { created } } }"#,
            Some("app"),
            None,
            None,
        );
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        let result: Value = serde_json::from_slice(&out.stdout).unwrap();
        assert_eq!(
            result["data"]["data"]["updateStreamRules"]["summary"],
            expected
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn inline_token_overrides_environment_and_empty_is_missing() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/2/tweets/search/stream/rules"))
        .and(header("authorization", "Bearer inline"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({})))
        .expect(1)
        .mount(&server)
        .await;
    let doc = r#"mutation { updateStreamRules(addJSON: "[]") { sent } }"#;
    let run = |token: &str| {
        Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
            .args(["graphql", "query", doc, token])
            .env("X_GW_APP_TOKEN", "app")
            .env("X_GW_TOKEN", "user")
            .env("NOKO_X_API_BASE_URL", server.uri())
            .output()
            .unwrap()
    };
    assert!(run("--token=inline").status.success());
    let empty = run("--token=");
    assert_eq!(empty.status.code(), Some(3));
    let error: Value = serde_json::from_slice(&empty.stderr).unwrap();
    assert_eq!(error["error"]["code"], "AUTH_MISSING");
    let missing = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
        .args(["graphql", "query", doc, "--token", "--json"])
        .env("NOKO_X_API_BASE_URL", server.uri())
        .output()
        .unwrap();
    assert_eq!(missing.status.code(), Some(2));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn omitted_optional_variable_is_distinct_from_explicit_null() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/2/tweets/search/stream/rules"))
        .and(body_json(json!({"delete":{"ids":["1"]}})))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({})))
        .expect(1)
        .mount(&server)
        .await;
    let query = r#"mutation R($dry: Boolean) { updateStreamRules(deleteJSON: "{\"ids\":[\"1\"]}", dryRun: $dry) { sent } }"#;
    let omitted = json!({"query": query, "variables": {}}).to_string();
    assert!(
        invoke(&server, &omitted, Some("app"), None, None)
            .status
            .success()
    );
    let explicit = json!({"query": query, "variables": {"dry": null}}).to_string();
    let out = invoke(&server, &explicit, Some("app"), None, None);
    assert_eq!(out.status.code(), Some(2));
    let error: Value = serde_json::from_slice(&out.stderr).unwrap();
    assert_eq!(error["error"]["code"], "VALIDATION_ERROR");
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}
