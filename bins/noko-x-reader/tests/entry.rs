//! Process-level reader CLI entry checks that never require a provider token.

use std::process::{Command, Output};

use serde_json::{Value, json};

fn command(args: &[&str]) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_noko-x-reader"));
    static HOME: std::sync::OnceLock<tempfile::TempDir> = std::sync::OnceLock::new();
    let home = HOME.get_or_init(|| tempfile::tempdir().expect("temporary HOME"));
    command
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(args)
        .env_remove("X_BEARER_TOKEN")
        .env_remove("X_GW_USER_MEMORY_JSON")
        .env_remove("X_GW_USER_MEMORY_PARTS")
        .env_remove("X_GW_USER_MEMORY_JSON_0")
        .env_remove("X_GW_USER_MEMORY_JSON_1");
    command
}

fn run(args: &[&str]) -> Output {
    command(args).output().expect("launch noko-x-reader")
}

fn expected_error(code: &str) -> Value {
    if matches!(code, "AUTH_MISSING" | "AUTH_INVALID") {
        json!({"ok": false, "error": {
            "code": code,
            "requestAttempts": 0,
            "retryAttempts": 0,
            "backoffMs": 0,
            "retryStopReason": "not-started",
            "retryable": false
        }})
    } else {
        json!({"ok": false, "error": {"code": code}})
    }
}

#[test]
fn canonical_graphql_entry_preflights_before_attempting_a_request() {
    let valid = r#"{ searchPosts(query: "invented") { pageInfo { nextToken } } }"#;
    for (args, code, error) in [
        (vec!["graphql", "query"], 2, "VALIDATION_ERROR"),
        (
            vec!["graphql", "query", "{...invalid}"],
            2,
            "VALIDATION_ERROR",
        ),
        (vec!["graphql", "query", valid], 3, "AUTH_MISSING"),
        (vec!["graphql", "schema"], 10, "UNSUPPORTED"),
    ] {
        let output = run(&args);
        assert_eq!(output.status.code(), Some(code));
        assert!(output.stdout.is_empty());
        assert_eq!(
            serde_json::from_slice::<Value>(&output.stderr).expect("safe JSON error"),
            expected_error(error)
        );
    }
}

#[test]
fn exact_lookup_accepts_only_supported_literals_before_requesting_auth() {
    for (document, code, error) in [
        (
            r#"{ posts(ids: ["901",902]) { posts { id } } }"#,
            3,
            "AUTH_MISSING",
        ),
        (
            r#"{ posts(ids: []) { posts { id } } }"#,
            2,
            "VALIDATION_ERROR",
        ),
        (
            r#"{ posts(ids: [null]) { posts { id } } }"#,
            2,
            "VALIDATION_ERROR",
        ),
        (
            r#"{ posts(ids: ["901,902"]) { posts { id } } }"#,
            2,
            "VALIDATION_ERROR",
        ),
        (
            r#"{ posts(ids: ["901"], includePromoted: true) { posts { id } } }"#,
            10,
            "UNSUPPORTED",
        ),
        (
            r#"{ posts(ids: ["901"]) { lookupAvailability { detail } } }"#,
            10,
            "UNSUPPORTED",
        ),
        (
            r#"query Batch($ids: [ID!]!) { posts(ids: $ids) { posts { id } } }"#,
            10,
            "UNSUPPORTED",
        ),
    ] {
        let output = run(&["graphql", "query", document]);
        assert_eq!(output.status.code(), Some(code));
        assert!(output.stdout.is_empty());
        assert_eq!(
            serde_json::from_slice::<Value>(&output.stderr).expect("safe JSON error"),
            expected_error(error)
        );
    }
}

#[test]
fn tier_health_and_version_remain_available_without_auth() {
    for args in [["--json", "version"], ["--pretty", "health"]] {
        let output = run(&args);
        assert!(output.status.success());
        assert!(output.stderr.is_empty());
        let result: Value = serde_json::from_slice(&output.stdout).expect("safe JSON metadata");
        assert_eq!(result["name"], "noko-x-reader");
        assert_eq!(result["runtime"], "rust");
    }
}

#[test]
fn malformed_user_memory_is_validated_after_graphql_and_bearer_preflight() {
    let document = r#"{ searchPosts(query: "invented") { pageInfo { nextToken } } }"#;
    let malformed_cache = r#"[{"id":"123","username":"fictional","name":"synthetic profile","extra":"unsafe fixture"}]"#;
    let read = ["graphql", "query", document];
    let cases = [
        (
            command(&["graphql", "query", "{...invalid}"])
                .env("X_BEARER_TOKEN", "fixture-bearer")
                .env("X_GW_USER_MEMORY_JSON", malformed_cache)
                .output(),
            2,
            expected_error("VALIDATION_ERROR"),
        ),
        (
            command(&read)
                .env("X_GW_USER_MEMORY_JSON", malformed_cache)
                .output(),
            3,
            expected_error("AUTH_MISSING"),
        ),
        (
            command(&read)
                .env("X_BEARER_TOKEN", "fixture invalid bearer")
                .env("X_GW_USER_MEMORY_JSON", malformed_cache)
                .output(),
            4,
            expected_error("AUTH_INVALID"),
        ),
    ];
    for (output, exit, expected) in cases {
        let output = output.expect("launch CLI preflight");
        assert_eq!(output.status.code(), Some(exit));
        assert!(output.stdout.is_empty());
        assert_eq!(
            serde_json::from_slice::<Value>(&output.stderr).expect("safe JSON error"),
            expected
        );
    }

    let expected = json!({"ok": false, "error": {
        "code": "VALIDATION_ERROR", "requestAttempts": 0, "retryAttempts": 0,
        "backoffMs": 0, "retryStopReason": "not-started", "retryable": false
    }});
    let outputs = [
        command(&read)
            .env("X_BEARER_TOKEN", "fixture-bearer")
            .env("X_GW_USER_MEMORY_JSON", malformed_cache)
            .output(),
        command(&read)
            .env("X_BEARER_TOKEN", "fixture-bearer")
            .env("X_GW_USER_MEMORY_JSON", "[]")
            .env("X_GW_USER_MEMORY_PARTS", "2")
            .env("X_GW_USER_MEMORY_JSON_0", "[")
            .output(),
    ];
    for output in outputs {
        let output = output.expect("launch CLI user-memory validation");
        assert_eq!(output.status.code(), Some(2));
        assert!(output.stdout.is_empty());
        assert_eq!(
            serde_json::from_slice::<Value>(&output.stderr).expect("safe JSON error"),
            expected
        );
    }
}

#[test]
fn account_me_validates_before_requiring_a_user_bearer() {
    let args = [
        "graphql",
        "query",
        "query { self: accountMe { id username } }",
        "--json",
    ];
    let missing = command(&args)
        .env("X_GW_APP_TOKEN", "synthetic-application-token")
        .output()
        .expect("launch reader account command");
    assert_eq!(missing.status.code(), Some(3));
    assert!(missing.stdout.is_empty());
    assert_eq!(
        serde_json::from_slice::<Value>(&missing.stderr).expect("safe JSON auth error"),
        expected_error("AUTH_MISSING")
    );

    let invalid = command(&args)
        .env("X_BEARER_TOKEN", "invalid bearer fixture")
        .output()
        .expect("launch reader account command with an invalid bearer");
    assert_eq!(invalid.status.code(), Some(4));
    assert!(invalid.stdout.is_empty());
    assert_eq!(
        serde_json::from_slice::<Value>(&invalid.stderr).expect("safe JSON auth error"),
        expected_error("AUTH_INVALID")
    );

    for document in [
        "{ accountMe { privateEmail } }",
        "{ accountMe(id: 901) { id } }",
    ] {
        let unsupported = run(&["graphql", "query", document]);
        assert_eq!(unsupported.status.code(), Some(10));
        assert!(unsupported.stdout.is_empty());
        assert_eq!(
            serde_json::from_slice::<Value>(&unsupported.stderr)
                .expect("safe JSON validation error"),
            expected_error("UNSUPPORTED")
        );
    }
}

fn run_json_stdin(mut command: Command, config: &[u8]) -> Output {
    use std::{io::Write, process::Stdio};

    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("launch reader stdin command");
    child
        .stdin
        .take()
        .expect("reader stdin")
        .write_all(config)
        .expect("send reader config");
    child.wait_with_output().expect("reader command exit")
}

#[test]
fn sdk_query_reads_one_bare_config_and_preflights_before_transport() {
    let cases: [(&[u8], i32, &str); 11] = [
        (
            br#"{"operation":"searchPosts","arguments":{"query":"invented"}}"#,
            3,
            "AUTH_MISSING",
        ),
        (
            br#"{"operation":"posts","arguments":{"ids":["901"]}}"#,
            3,
            "AUTH_MISSING",
        ),
        (
            br#"{"queryTemplate":"{ accountMe { id } }","providerFailure":"output"}"#,
            3,
            "AUTH_MISSING",
        ),
        (br#"{"operation":"postCreate"}"#, 10, "UNSUPPORTED"),
        (
            br#"{"operation":"accountMe","usageCache":true,"usageScope":"fixture.app"}"#,
            3,
            "AUTH_MISSING",
        ),
        (
            br#"{"operation":"accountMe","usageCache":"true"}"#,
            2,
            "VALIDATION_ERROR",
        ),
        (
            br#"{"operation":"accountMe","usageCache":true,"usageScope":[]}"#,
            2,
            "VALIDATION_ERROR",
        ),
        (
            br#"{"operation":"accountMe","usageCache":true,"usageScope":"invalid scope"}"#,
            2,
            "VALIDATION_ERROR",
        ),
        (
            br#"{"operation":"accountMe","postprocess":"summary"}"#,
            10,
            "UNSUPPORTED",
        ),
        (
            br#"{"operation":"accountMe"} {"operation":"accountMe"}"#,
            2,
            "VALIDATION_ERROR",
        ),
        (
            br#"{"operation":"accountMe","userCache":"true"}"#,
            2,
            "VALIDATION_ERROR",
        ),
    ];
    for (config, code, category) in cases {
        let output = run_json_stdin(command(&["--json", "sdk-query", "--retry", "0"]), config);
        assert_eq!(output.status.code(), Some(code));
        assert!(output.stdout.is_empty());
        let error: Value = serde_json::from_slice(&output.stderr).expect("static SDK error");
        assert_eq!(error["error"]["code"], category);
        assert_eq!(error["error"]["requestAttempts"], 0);
    }

    for config in [
        &br#"{"operation":"posts","arguments":{"ids":["901"]},"userCache":true}"#[..],
        &br#"{"operation":"accountMe","usageCache":true}"#[..],
    ] {
        let mut standalone = command(&["sdk-query"]);
        standalone
            .env_remove("NOKO_PLUGIN_ID")
            .env_remove("NOKO_PLUGIN_STATE_DIR")
            .env("X_BEARER_TOKEN", "synthetic-standalone-preflight");
        let output = run_json_stdin(standalone, config);
        assert_eq!(output.status.code(), Some(2));
        assert!(output.stdout.is_empty());
        let error: Value = serde_json::from_slice(&output.stderr).expect("static SDK cache error");
        assert_eq!(error["error"]["code"], "VALIDATION_ERROR");
        assert_eq!(error["error"]["requestAttempts"], 0);
    }
}

#[test]
fn collect_entry_rejects_invalid_options_and_returns_empty_lookup_without_auth() {
    for (config, code) in [
        (&br#"{"options":{"mode":"lookup","ids":["901"],"expectedHandle":"fixture","expectedAccount":"501"}}"#[..], "AUTH_MISSING"),
        (&br#"{"options":{"mode":"lookup","ids":["901","901"],"expectedHandle":"fixture","expectedAccount":"501"}}"#[..], "VALIDATION_ERROR"),
        (&br#"{"options":{"mode":"lookup","ids":[],"expectedHandle":"fixture","expectedAccount":"501"},"usageCache":"true"}"#[..], "VALIDATION_ERROR"),
        (&br#"{"options":{"expectedHandle":"fixture"}}"#[..], "VALIDATION_ERROR"),
    ] {
        let output = run_json_stdin(command(&["--json", "collect", "--retry", "0"]), config);
        assert!(!output.status.success());
        assert!(output.stdout.is_empty());
        let error: Value = serde_json::from_slice(&output.stderr).expect("static collection error");
        assert_eq!(error["error"]["code"], code);
        assert_eq!(error["error"]["requestAttempts"], 0);
    }

    let mut local = command(&["collect", "--pretty"]);
    local
        .env_remove("NOKO_PLUGIN_ID")
        .env_remove("NOKO_PLUGIN_STATE_DIR");
    let output = run_json_stdin(
        local,
        br#"{"options":{"mode":"lookup","ids":[],"expectedHandle":"fixture","expectedAccount":"501"},"userCache":true,"usageCache":true,"context":{"fixture":1}}"#,
    );
    assert!(output.status.success());
    assert!(output.stderr.is_empty());
    let result: Value = serde_json::from_slice(&output.stdout).expect("collection payload");
    assert_eq!(
        result,
        json!({"ok":true,"data":{
            "posts":[], "requestedIds":[], "returnedIds":[], "deferredIds":[], "pendingIds":[],
            "accountId":"501", "complete":true, "failures":[], "context":{"fixture":1}
        }})
    );
}

#[test]
fn default_collect_options_reach_the_account_preflight() {
    let output = run_json_stdin(
        command(&["collect"]),
        br#"{"options":{"expectedHandle":"fixture_owner","authorHandles":["fixture_author"],
            "start":"2024-02-01T00:00:00Z","end":"2024-02-01T01:00:00Z",
            "earliest":"2024-01-31T00:00:00Z"}}"#,
    );
    let error: Value = serde_json::from_slice(&output.stderr).expect("safe auth result");
    assert_eq!(output.status.code(), Some(3));
    assert_eq!(error, expected_error("AUTH_MISSING"));
    assert!(output.stdout.is_empty());
}

fn digest_command() -> Command {
    let mut command = command(&["--json", "digest"]);
    for name in [
        "NOKO_PLUGIN_ID",
        "NOKO_PLUGIN_STATE_DIR",
        "NOKO_WORKFLOW_WORKING_DIR",
        "NOKO_ARTIFACT_DIR",
        "NOKO_X_DIGEST_ACCOUNT_USERNAME",
        "RIELA_X_DIGEST_ACCOUNT_USERNAME",
        "X_GW_ACCOUNT_USERNAME",
        "NOKO_X_DIGEST_STATE_FILE",
        "RIELA_X_DIGEST_STATE_FILE",
        "NOKO_X_DIGEST_LOOKBACK_MINUTES",
        "RIELA_X_DIGEST_LOOKBACK_MINUTES",
        "NOKO_X_DIGEST_MAX_POSTS",
        "RIELA_X_DIGEST_MAX_POSTS",
    ] {
        command.env_remove(name);
    }
    command
}

fn digest(command: Command, input: Value) -> Value {
    let output = run_json_stdin(command, &serde_json::to_vec(&input).unwrap());
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(output.stderr.is_empty());
    let envelope: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(envelope["ok"], true);
    assert_eq!(envelope["data"]["addon"], "noko/x-digest");
    envelope["data"].clone()
}

#[test]
fn digest_pure_commands_compose_upstream_payloads_without_host_state_or_provider_auth() {
    let normalized = digest(
        digest_command(),
        json!({
            "version":"1", "operation":"normalize-fetched-posts", "stepId":"normalize-fixture",
            "upstream":[
                {"output":{"payload":{"windowStartIso":"2024-01-01T00:00:00Z",
                    "requestedAt":"2024-01-01T02:00:00Z","maxPosts":50,"sinceId":"100"}}},
                {"output":{"payload":{"xGateway":{"data":{"data":{"followingTimeline":{
                    "posts":[
                        {"id":"101","text":"Invented post","createdAt":"2024-01-01T01:00:00Z",
                         "author":{"username":"fictional"},"metrics":{"impressionCount":17}},
                        {"id":"102","text":"Outside","createdAt":"2024-01-02T00:00:00Z"}
                    ],
                    "pageInfo":{"nextToken":"fictional-token"}
                }}}}}}}
            ]
        }),
    );
    assert_eq!(normalized["when"]["always"], true);
    assert_eq!(normalized["stepId"], "normalize-fixture");
    assert_eq!(normalized["status"], "ok");
    assert_eq!(normalized["maxFetchedPostId"], "102");
    assert_eq!(
        normalized["selectedPosts"][0]["postUrl"],
        "https://x.com/fictional/status/101"
    );
    assert_eq!(normalized["selectedPosts"].as_array().unwrap().len(), 1);

    let validated = digest(
        digest_command(),
        json!({
            "operation":"validate-summary-output","upstream":[
                {"output":{"payload":normalized}},
                {"output":{"payload":{"shouldSendTelegram":true,"topicDigests":[
                    {"topic":"Invented topic","reason":"Test contract","summary":"Fixture summary",
                     "sourcePostIds":["101","999"]}
                ]}}}
            ]
        }),
    );
    assert_eq!(validated["when"]["should_send_telegram"], true);
    assert_eq!(validated["maxFetchedPostId"], "102");
    assert_eq!(
        validated["topicDigests"][0]["sourcePostIds"],
        json!(["101"])
    );
    assert_eq!(validated["topicDigests"][0]["invalidSourcePostIdCount"], 1);
    assert_eq!(
        validated["topicDigests"][0]["totalViewCount"].as_f64(),
        Some(17.0)
    );
    assert!(
        validated["replyText"]
            .as_str()
            .unwrap()
            .contains("Invented topic")
    );

    let no_output = digest(
        digest_command(),
        json!({
            "operation":"no-digest-output","upstream":[{"output":{"payload":{
                "maxFetchedPostId":"102","persisted":true
            }}}]
        }),
    );
    assert_eq!(no_output["status"], "no_digest");
    assert_eq!(no_output["maxFetchedPostId"], "102");
    assert_eq!(no_output["persisted"], true);
    assert_eq!(no_output["shouldSendTelegram"], false);
    assert_eq!(no_output["when"]["always"], true);
}

fn private_root() -> (tempfile::TempDir, std::path::PathBuf) {
    use std::os::unix::fs::PermissionsExt;

    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().canonicalize().unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    (directory, path)
}

#[test]
fn digest_file_state_round_trips_beneath_the_reserved_workflow_root() {
    use std::os::unix::fs::PermissionsExt;

    let (_directory, root) = private_root();
    let file = ".private/digest-fixture.json";
    std::fs::create_dir(root.join(".private")).unwrap();
    std::fs::set_permissions(
        root.join(".private"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    let runtime = || {
        let mut command = digest_command();
        command
            .env("NOKO_PLUGIN_ID", "x")
            .env("NOKO_WORKFLOW_WORKING_DIR", &root);
        command
    };
    let persisted = digest(
        runtime(),
        json!({
            "operation":"persist-state","nowIso":"2024-01-01T02:00:00Z",
            "workflowInput":{"stateFile":file},
            "upstream":[{"output":{"payload":{
                "maxFetchedPostId":"102","shouldSendTelegram":true,
                "replyText":"Invented digest", "topicDigests":[{"topic":"Fixture"}]
            }}}]
        }),
    );
    assert_eq!(persisted["persisted"], true);
    assert_eq!(persisted["when"]["should_send_telegram"], true);
    assert_eq!(persisted["stateBackend"], "file");

    let mut read = runtime();
    read.env("NOKO_X_DIGEST_ACCOUNT_USERNAME", "ignored_env_account")
        .env("RIELA_X_DIGEST_ACCOUNT_USERNAME", "ignored_legacy_account")
        .env("NOKO_X_DIGEST_MAX_POSTS", "100")
        .env("RIELA_X_DIGEST_LOOKBACK_MINUTES", "30");
    let read_config = json!({
        "operation":"read-state","nowIso":"2024-01-01T02:30:00Z",
        "workflowInput":{"stateFile":file,"accountUsername":"@fixture_account"}
    });
    let restored = digest(read, read_config.clone());
    assert_eq!(restored["accountUsername"], "@fixture_account");
    assert_eq!(restored["accountUsernameBare"], "fixture_account");
    assert_eq!(restored["maxPosts"], 50);
    assert_eq!(restored["windowStartIso"], "2024-01-01T02:00:00Z");
    assert_eq!(restored["sinceId"], "102");
    assert_eq!(restored["previousState"]["retainedTopicCount"], 1);
    assert_eq!(restored["when"]["always"], true);

    for (workflow_input, exit, code) in [
        (json!({"stateFile":file}), 2, "VALIDATION_ERROR"),
        (
            json!({"stateFile":"../fixture-outside.json","accountUsername":"fixture_account"}),
            5,
            "PERMISSION_DENIED",
        ),
    ] {
        let output = run_json_stdin(
            runtime(),
            &serde_json::to_vec(&json!({
                "operation":"read-state","workflowInput":workflow_input
            }))
            .unwrap(),
        );
        assert_eq!(output.status.code(), Some(exit));
        assert!(output.stdout.is_empty());
        let error: Value = serde_json::from_slice(&output.stderr).unwrap();
        assert_eq!(error, json!({"ok":false,"error":{"code":code}}));
    }

    let unhosted = run_json_stdin(digest_command(), &serde_json::to_vec(&read_config).unwrap());
    assert_eq!(unhosted.status.code(), Some(2));
    assert!(unhosted.stdout.is_empty());
    assert!(!String::from_utf8_lossy(&unhosted.stderr).contains(file));
}

#[test]
fn digest_kv_isolated_by_workflow_scope_and_uses_canonical_account_env() {
    let (_directory, root) = private_root();
    let runtime = || {
        let mut command = digest_command();
        command
            .env("NOKO_PLUGIN_ID", "x")
            .env("NOKO_PLUGIN_STATE_DIR", &root)
            .env("NOKO_X_DIGEST_ACCOUNT_USERNAME", "@fixture_account")
            .env("RIELA_X_DIGEST_ACCOUNT_USERNAME", "other_fixture")
            .env("X_GW_ACCOUNT_USERNAME", "older_fixture");
        command
    };
    let persisted = digest(
        runtime(),
        json!({
            "operation":"persist-state","stateBackend":"kv","workflowId":"fixture-workflow",
            "nowIso":"2024-01-01T02:00:00Z",
            "upstream":[{"output":{"payload":{"maxFetchedPostId":"144","replyText":"Synthetic"}}}]
        }),
    );
    assert_eq!(persisted["persisted"], true);
    assert_eq!(persisted["stateBackend"], "kv");
    assert_eq!(persisted["stateScope"], "fixture-workflow");
    let config = |workflow| {
        json!({
            "operation":"read-state","stateBackend":"kv","workflowId":workflow,
            "nowIso":"2024-01-01T02:00:00Z"
        })
    };
    let mut oversized_result = json!({
        "operation":"persist-state","stateBackend":"kv","workflowId":"fixture-workflow",
        "upstream":[{"output":{"payload":{"maxFetchedPostId":"145","replyText":""}}}]
    });
    let header_bytes = serde_json::to_vec(&oversized_result).unwrap().len();
    oversized_result["upstream"][0]["output"]["payload"]["replyText"] =
        json!("q".repeat(8_000_000 - header_bytes));
    let encoded = serde_json::to_vec(&oversized_result).unwrap();
    assert_eq!(encoded.len(), 8_000_000);
    let rejected = run_json_stdin(runtime(), &encoded);
    assert_eq!(rejected.status.code(), Some(2));
    assert!(rejected.stdout.is_empty());

    let same = digest(runtime(), config("fixture-workflow"));
    assert_eq!(same["accountUsername"], "@fixture_account");
    assert_eq!(same["sinceId"], "144");
    let isolated = digest(runtime(), config("other-fixture"));
    assert_eq!(isolated["sinceId"], "");
}

#[test]
fn digest_rejects_unrecognized_configuration_without_echoing_input() {
    for (config, code) in [
        (json!({"operation":"not-a-digest"}), "UNSUPPORTED"),
        (
            json!({"operation":"read-state","version":"2"}),
            "VALIDATION_ERROR",
        ),
        (
            json!({"operation":"no-digest-output","upstream":"private-fixture"}),
            "VALIDATION_ERROR",
        ),
        (
            json!({"operation":"read-state","env":{"X_BEARER_TOKEN":"private-fixture"}}),
            "VALIDATION_ERROR",
        ),
    ] {
        let output = run_json_stdin(digest_command(), &serde_json::to_vec(&config).unwrap());
        assert!(!output.status.success());
        assert!(output.stdout.is_empty());
        let stderr = String::from_utf8(output.stderr).unwrap();
        let error: Value = serde_json::from_str(&stderr).unwrap();
        assert_eq!(error["error"]["code"], code);
        assert!(!stderr.contains("private-fixture"));
    }
}

#[test]
fn following_timeline_cli_validates_literal_and_sdk_arguments_before_auth() {
    for (query, exit, code) in [
        (
            "{ followingTimeline(maxResults: 5, maxUsers: 2, maxResultsPerUser: 5) { posts { id } } }",
            3,
            "AUTH_MISSING",
        ),
        (
            "{ followingTimeline(maxUsers: 0) { posts { id } } }",
            2,
            "VALIDATION_ERROR",
        ),
    ] {
        let output = run(&["graphql", "query", query]);
        assert_eq!(output.status.code(), Some(exit));
        assert!(output.stdout.is_empty());
        let error: Value = serde_json::from_slice(&output.stderr).unwrap();
        assert_eq!(error["error"]["code"], code);
    }

    for (body, exit, code) in [
        (
            &br#"{"operation":"followingTimeline","arguments":{"maxResults":5},
                "select":{"posts":{"id":true}}}"#[..],
            3,
            "AUTH_MISSING",
        ),
        (
            &br#"{"queryTemplate":"{ feed: followingTimeline(maxUsers: 2) { posts { postId:id } } }"}"#[..],
            3,
            "AUTH_MISSING",
        ),
        (
            &br#"{"operation":"followingTimeline","arguments":{"maxUsers":0},
                "select":{"posts":{"id":true}}}"#[..],
            2,
            "VALIDATION_ERROR",
        ),
    ] {
        let output = run_json_stdin(command(&["sdk-query"]), body);
        assert_eq!(output.status.code(), Some(exit));
        assert!(output.stdout.is_empty());
        let error: Value = serde_json::from_slice(&output.stderr).unwrap();
        assert_eq!(error["error"]["code"], code);
        assert_eq!(error["error"]["requestAttempts"], 0);
    }
}
