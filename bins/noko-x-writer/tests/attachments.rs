use serde_json::{Value, json};
use std::process::Command;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, method, path},
};

#[tokio::test(flavor = "multi_thread")]
async fn bearer_post_and_dm_include_uploaded_media() {
    for direct in [false, true] {
        let server = MockServer::start().await;
        for (route, body) in [
            ("/2/media/upload/initialize", json!({"data":{"id":"123"}})),
            ("/2/media/upload/123/append", json!({})),
            ("/2/media/upload/123/finalize", json!({})),
        ] {
            Mock::given(method("POST"))
                .and(path(route))
                .respond_with(ResponseTemplate::new(200).set_body_json(body))
                .expect(1)
                .mount(&server)
                .await;
        }
        let (route, expected, response) = if direct {
            (
                "/2/dm_conversations/with/1/messages",
                json!({"text":"hello","attachments":[{"media_id":"123"}]}),
                json!({"data":{"dm_event_id":"7"}}),
            )
        } else {
            (
                "/2/tweets",
                json!({"text":"hello","media":{"media_ids":["123"]}}),
                json!({"data":{"id":"7"}}),
            )
        };
        Mock::given(method("POST"))
            .and(path(route))
            .and(body_json(expected))
            .respond_with(ResponseTemplate::new(200).set_body_json(response))
            .expect(1)
            .mount(&server)
            .await;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let file = root.join("a.png");
        std::fs::write(&file, b"synthetic").unwrap();
        let argument = serde_json::to_string(file.to_str().unwrap()).unwrap();
        let field = if direct {
            "createDirectMessage(participantId: \"1\", text: \"hello\""
        } else {
            "createPost(text: \"hello\""
        };
        let document = format!(
            "mutation {{ {field}, attachments: [{{kind: \"image\", filePath: {argument}}}]) {{ id }} }}"
        );
        let output = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
            .args(["graphql", "query", &document, "--json"])
            .env("X_GW_TOKEN", "synthetic")
            .env("NOKO_X_API_BASE_URL", server.uri())
            .env("NOKO_PLUGIN_ALLOWED_READ_ROOTS", json!([root]).to_string())
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stdout)
        );
        let result: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(result["ok"], true);
        assert_eq!(server.received_requests().await.unwrap().len(), 4);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn oauth1_post_uploads_and_signs_final_write() {
    use wiremock::matchers::body_string_contains;
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/1.1/media/upload.json"))
        .and(body_string_contains("command=INIT"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"media_id_string":"123"})))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/1.1/media/upload.json"))
        .and(body_string_contains("APPEND"))
        .respond_with(ResponseTemplate::new(204))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/1.1/media/upload.json"))
        .and(body_string_contains("command=FINALIZE"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({})))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/2/tweets"))
        .and(body_json(
            json!({"text":"hello","media":{"media_ids":["123"]}}),
        ))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":{"id":"7"}})))
        .expect(1)
        .mount(&server)
        .await;
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let file = root.join("a.png");
    std::fs::write(&file, b"synthetic").unwrap();
    let argument = serde_json::to_string(file.to_str().unwrap()).unwrap();
    let document = format!(
        "mutation {{ createPost(text: \"hello\", attachments: [{{kind: \"image\", filePath: {argument}}}]) {{ id }} }}"
    );
    let output = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
        .args(["graphql", "query", &document, "--json"])
        .env_remove("X_GW_TOKEN")
        .env("X_GW_CONSUMER_KEY", "synthetic-consumer")
        .env("X_GW_CONSUMER_SECRET", "synthetic-secret")
        .env("X_GW_ACCESS_TOKEN", "synthetic-token")
        .env("X_GW_ACCESS_TOKEN_SECRET", "synthetic-token-secret")
        .env("NOKO_X_API_BASE_URL", server.uri())
        .env("NOKO_PLUGIN_ALLOWED_READ_ROOTS", json!([root]).to_string())
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stdout)
    );
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 4);
    for request in requests {
        let header = request
            .headers
            .get("authorization")
            .unwrap()
            .to_str()
            .unwrap();
        assert!(header.starts_with("OAuth "));
        assert!(header.contains("oauth_signature="));
        assert!(!header.contains("synthetic-secret"));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn oauth1_dm_uploads_and_signs_final_message() {
    let server = MockServer::start().await;
    for (route, body) in [
        ("/2/media/upload/initialize", json!({"data":{"id":"123"}})),
        ("/2/media/upload/123/append", json!({})),
        ("/2/media/upload/123/finalize", json!({})),
        (
            "/2/dm_conversations/with/1/messages",
            json!({"data":{"dm_event_id":"7"}}),
        ),
    ] {
        Mock::given(method("POST"))
            .and(path(route))
            .respond_with(ResponseTemplate::new(200).set_body_json(body))
            .expect(1)
            .mount(&server)
            .await;
    }
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let file = root.join("a.png");
    std::fs::write(&file, b"synthetic").unwrap();
    let argument = serde_json::to_string(file.to_str().unwrap()).unwrap();
    let document = format!(
        "mutation {{ createDirectMessage(participantId: \"1\", text: \"hello\", attachments: [{{kind: \"image\", filePath: {argument}}}]) {{ id }} }}"
    );
    let output = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
        .args(["graphql", "query", &document, "--json"])
        .env_remove("X_GW_TOKEN")
        .env("X_GW_CONSUMER_KEY", "synthetic-consumer")
        .env("X_GW_CONSUMER_SECRET", "synthetic-secret")
        .env("X_GW_ACCESS_TOKEN", "synthetic-token")
        .env("X_GW_ACCESS_TOKEN_SECRET", "synthetic-token-secret")
        .env("NOKO_X_API_BASE_URL", server.uri())
        .env("NOKO_PLUGIN_ALLOWED_READ_ROOTS", json!([root]).to_string())
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stdout)
    );
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 4);
    for request in &requests {
        assert!(
            request
                .headers
                .get("authorization")
                .unwrap()
                .to_str()
                .unwrap()
                .starts_with("OAuth ")
        );
    }
    let last = requests.last().unwrap();
    assert_eq!(
        serde_json::from_slice::<Value>(&last.body).unwrap(),
        json!({"text":"hello","attachments":[{"media_id":"123"}]})
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn final_write_failure_is_not_retried() {
    let server = MockServer::start().await;
    for (route, body) in [
        ("/2/media/upload/initialize", json!({"data":{"id":"123"}})),
        ("/2/media/upload/123/append", json!({})),
        ("/2/media/upload/123/finalize", json!({})),
    ] {
        Mock::given(method("POST"))
            .and(path(route))
            .respond_with(ResponseTemplate::new(200).set_body_json(body))
            .expect(1)
            .mount(&server)
            .await;
    }
    Mock::given(method("POST"))
        .and(path("/2/tweets"))
        .respond_with(ResponseTemplate::new(500))
        .expect(1)
        .mount(&server)
        .await;
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let file = root.join("a.png");
    std::fs::write(&file, b"synthetic").unwrap();
    let argument = serde_json::to_string(file.to_str().unwrap()).unwrap();
    let document = format!(
        "mutation {{ createPost(text: \"hello\", attachments: [{{kind: \"image\", filePath: {argument}}}]) {{ id }} }}"
    );
    let output = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
        .args(["graphql", "query", &document, "--json", "--retry", "3"])
        .env("X_GW_TOKEN", "synthetic")
        .env("NOKO_X_API_BASE_URL", server.uri())
        .env("NOKO_PLUGIN_ALLOWED_READ_ROOTS", json!([root]).to_string())
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert_eq!(server.received_requests().await.unwrap().len(), 4);
}

fn invoke_case(
    server: &MockServer,
    document: &str,
    root: &std::path::Path,
    oauth1: bool,
) -> std::process::Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"));
    command
        .args(["graphql", "query", document, "--json"])
        .env("NOKO_X_API_BASE_URL", server.uri())
        .env("NOKO_PLUGIN_ALLOWED_READ_ROOTS", json!([root]).to_string())
        .env_remove("X_GW_TOKEN")
        .env_remove("X_GW_CONSUMER_KEY")
        .env_remove("X_GW_CONSUMER_SECRET")
        .env_remove("X_GW_ACCESS_TOKEN")
        .env_remove("X_GW_ACCESS_TOKEN_SECRET");
    if oauth1 {
        command
            .env("X_GW_CONSUMER_KEY", "fixture-consumer")
            .env("X_GW_CONSUMER_SECRET", "fixture-secret")
            .env("X_GW_ACCESS_TOKEN", "fixture-token")
            .env("X_GW_ACCESS_TOKEN_SECRET", "fixture-access-secret");
    } else {
        command.env("X_GW_TOKEN", "fixture-bearer");
    }
    command.output().unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn supplied_empty_attachments_fail_before_auth_or_provider_requests() {
    let server = MockServer::start().await;
    let fields = [
        "createPost(text: \"hi\"",
        "replyToPost(text: \"hi\", replyToPostId: \"1\"",
        "quotePost(text: \"hi\", quotedPostId: \"1\"",
        "createDirectMessage(participantId: \"1\", text: \"hi\"",
        "createDirectMessageInConversation(conversationId: \"1-2\", text: \"hi\"",
        "createDirectMessageConversation(participantIds: [\"1\", \"2\"], text: \"hi\"",
    ];
    for field in fields {
        let literal = format!("mutation {{ {field}, attachments: []) {{ id }} }}");
        let variable = json!({"query":format!("mutation M($a: [PostAttachmentInput!]) {{ {field}, attachments: $a) {{ id }} }}"),"variables":{"a":[]}}).to_string();
        for input in [literal, variable] {
            let output = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
                .args(["graphql", "query", &input, "--json"])
                .env("NOKO_X_API_BASE_URL", server.uri())
                .env_remove("X_GW_TOKEN")
                .env_remove("X_GW_CONSUMER_KEY")
                .env_remove("X_GW_CONSUMER_SECRET")
                .env_remove("X_GW_ACCESS_TOKEN")
                .env_remove("X_GW_ACCESS_TOKEN_SECRET")
                .output()
                .unwrap();
            assert_eq!(
                output.status.code(),
                Some(2),
                "{}",
                String::from_utf8_lossy(&output.stdout)
            );
            assert_eq!(
                serde_json::from_slice::<Value>(&output.stderr).unwrap()["error"]["code"],
                "VALIDATION_ERROR"
            );
            let dir = tempfile::tempdir().unwrap();
            for oauth1 in [false, true] {
                let output = invoke_case(&server, &input, dir.path(), oauth1);
                assert_eq!(output.status.code(), Some(2));
                assert_eq!(
                    serde_json::from_slice::<Value>(&output.stderr).unwrap()["error"]["code"],
                    "VALIDATION_ERROR"
                );
            }
        }
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn alt_text_metadata_is_only_sent_for_posts() {
    use wiremock::matchers::body_string_contains;
    for oauth1 in [false, true] {
        for direct in [false, true] {
            let server = MockServer::start().await;
            let legacy = oauth1 && !direct;
            if legacy {
                for (pattern, response) in [
                    ("command=INIT", json!({"media_id_string":"123"})),
                    ("APPEND", json!({})),
                    ("command=FINALIZE", json!({})),
                ] {
                    Mock::given(method("POST"))
                        .and(path("/1.1/media/upload.json"))
                        .and(body_string_contains(pattern))
                        .respond_with(ResponseTemplate::new(200).set_body_json(response))
                        .expect(1)
                        .mount(&server)
                        .await;
                }
            } else {
                for (route, response) in [
                    ("/2/media/upload/initialize", json!({"data":{"id":"123"}})),
                    ("/2/media/upload/123/append", json!({})),
                    ("/2/media/upload/123/finalize", json!({})),
                ] {
                    Mock::given(method("POST"))
                        .and(path(route))
                        .respond_with(ResponseTemplate::new(200).set_body_json(response))
                        .expect(1)
                        .mount(&server)
                        .await;
                }
            }
            if !direct {
                let (route, body) = if legacy {
                    (
                        "/1.1/media/metadata/create.json",
                        json!({"media_id":"123","alt_text":{"text":"description"}}),
                    )
                } else {
                    (
                        "/2/media/metadata",
                        json!({"id":"123","metadata":{"alt_text":{"text":"description"}}}),
                    )
                };
                Mock::given(method("POST"))
                    .and(path(route))
                    .and(body_json(body))
                    .respond_with(ResponseTemplate::new(200).set_body_json(json!({})))
                    .expect(1)
                    .mount(&server)
                    .await;
            }
            let (route, response) = if direct {
                (
                    "/2/dm_conversations/with/1/messages",
                    json!({"data":{"dm_event_id":"7"}}),
                )
            } else {
                ("/2/tweets", json!({"data":{"id":"7"}}))
            };
            Mock::given(method("POST"))
                .and(path(route))
                .respond_with(ResponseTemplate::new(200).set_body_json(response))
                .expect(1)
                .mount(&server)
                .await;
            let dir = tempfile::tempdir().unwrap();
            let root = dir.path().canonicalize().unwrap();
            let file = root.join("a.png");
            std::fs::write(&file, b"fixture").unwrap();
            let argument = serde_json::to_string(file.to_str().unwrap()).unwrap();
            let field = if direct {
                "createDirectMessage(participantId: \"1\", text: \"hello\""
            } else {
                "createPost(text: \"hello\""
            };
            let document = format!(
                "mutation {{ {field}, attachments: [{{kind: \"image\", filePath: {argument}, altText: \"description\"}}]) {{ id }} }}"
            );
            let output = invoke_case(&server, &document, &root, oauth1);
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stdout)
            );
            let requests = server.received_requests().await.unwrap();
            assert_eq!(requests.len(), if direct { 4 } else { 5 });
            let paths: Vec<_> = requests.iter().map(|r| r.url.path()).collect();
            let expected_paths = if legacy {
                vec![
                    "/1.1/media/upload.json",
                    "/1.1/media/upload.json",
                    "/1.1/media/upload.json",
                    "/1.1/media/metadata/create.json",
                    "/2/tweets",
                ]
            } else if direct {
                vec![
                    "/2/media/upload/initialize",
                    "/2/media/upload/123/append",
                    "/2/media/upload/123/finalize",
                    "/2/dm_conversations/with/1/messages",
                ]
            } else {
                vec![
                    "/2/media/upload/initialize",
                    "/2/media/upload/123/append",
                    "/2/media/upload/123/finalize",
                    "/2/media/metadata",
                    "/2/tweets",
                ]
            };
            assert_eq!(paths, expected_paths);
            if legacy {
                assert!(requests[0].body.starts_with(b"command=INIT&"));
                assert!(requests[1].body.windows(6).any(|part| part == b"APPEND"));
                assert_eq!(requests[2].body, b"command=FINALIZE&media_id=123");
            }
            let final_body: Value = serde_json::from_slice(&requests.last().unwrap().body).unwrap();
            assert_eq!(
                final_body,
                if direct {
                    json!({"text":"hello","attachments":[{"media_id":"123"}]})
                } else {
                    json!({"text":"hello","media":{"media_ids":["123"]}})
                }
            );
            if direct {
                assert!(requests.iter().all(|r| !r.url.path().contains("metadata")));
            }
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn omitted_attachments_keep_post_and_dm_requests_working() {
    for direct in [false, true] {
        let server = MockServer::start().await;
        let (route, expected, response, document) = if direct {
            (
                "/2/dm_conversations/with/1/messages",
                json!({"text":"hello"}),
                json!({"data":{"dm_event_id":"7"}}),
                "mutation { createDirectMessage(participantId: \"1\", text: \"hello\") { id } }",
            )
        } else {
            (
                "/2/tweets",
                json!({"text":"hello"}),
                json!({"data":{"id":"7"}}),
                "mutation { createPost(text: \"hello\") { id } }",
            )
        };
        Mock::given(method("POST"))
            .and(path(route))
            .and(body_json(expected))
            .respond_with(ResponseTemplate::new(200).set_body_json(response))
            .expect(1)
            .mount(&server)
            .await;
        let dir = tempfile::tempdir().unwrap();
        let output = invoke_case(&server, document, dir.path(), false);
        assert!(
            output.status.success(),
            "status: {:?}; stdout: {}; stderr: {}",
            output.status.code(),
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn real_multipart_chunks_preserve_all_bytes_indices_and_order() {
    for oauth1 in [false, true] {
        let server = MockServer::start().await;
        let chunk = if oauth1 { 1024 * 1024 } else { 4 * 1024 * 1024 };
        let data: Vec<u8> = (0..chunk + 97).map(|index| (index % 251) as u8).collect();
        if oauth1 {
            for (pattern, response, count) in [
                ("command=INIT", json!({"media_id_string":"123"}), 1),
                ("APPEND", json!({}), 2),
                ("command=FINALIZE", json!({}), 1),
            ] {
                Mock::given(method("POST"))
                    .and(path("/1.1/media/upload.json"))
                    .and(move |request: &wiremock::Request| {
                        request
                            .body
                            .windows(pattern.len())
                            .any(|part| part == pattern.as_bytes())
                    })
                    .respond_with(ResponseTemplate::new(200).set_body_json(response))
                    .expect(count)
                    .mount(&server)
                    .await;
            }
        } else {
            for (route, response, count) in [
                (
                    "/2/media/upload/initialize",
                    json!({"data":{"id":"123"}}),
                    1,
                ),
                ("/2/media/upload/123/append", json!({}), 2),
                ("/2/media/upload/123/finalize", json!({}), 1),
            ] {
                Mock::given(method("POST"))
                    .and(path(route))
                    .respond_with(ResponseTemplate::new(200).set_body_json(response))
                    .expect(count)
                    .mount(&server)
                    .await;
            }
        }
        Mock::given(method("POST"))
            .and(path("/2/tweets"))
            .and(body_json(
                json!({"text":"hello","media":{"media_ids":["123"]}}),
            ))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":{"id":"7"}})))
            .expect(1)
            .mount(&server)
            .await;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let file = root.join("a.png");
        std::fs::write(&file, &data).unwrap();
        let argument = serde_json::to_string(file.to_str().unwrap()).unwrap();
        let document = format!(
            "mutation {{ createPost(text: \"hello\", attachments: [{{kind: \"image\", filePath: {argument}}}]) {{ id }} }}"
        );
        let output = invoke_case(&server, &document, &root, oauth1);
        assert!(
            output.status.success(),
            "status: {:?}; stdout: {}; stderr: {}",
            output.status.code(),
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 5);
        assert_eq!(
            requests[0].url.path(),
            if oauth1 {
                "/1.1/media/upload.json"
            } else {
                "/2/media/upload/initialize"
            }
        );
        for index in 0..2 {
            let request = &requests[index + 1];
            assert_eq!(
                request.url.path(),
                if oauth1 {
                    "/1.1/media/upload.json"
                } else {
                    "/2/media/upload/123/append"
                }
            );
            let content_type = request
                .headers
                .get("content-type")
                .unwrap()
                .to_str()
                .unwrap();
            let boundary = content_type
                .strip_prefix("multipart/form-data; boundary=")
                .unwrap();
            let header = if oauth1 {
                format!(
                    "--{boundary}\r\nContent-Disposition: form-data; name=\"command\"\r\n\r\nAPPEND\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"media_id\"\r\n\r\n123\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"segment_index\"\r\n\r\n{index}\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"media\"; filename=\"media\"\r\nContent-Type: image/png\r\n\r\n"
                )
            } else {
                format!(
                    "--{boundary}\r\nContent-Disposition: form-data; name=\"segment_index\"\r\n\r\n{index}\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"media\"; filename=\"media\"\r\nContent-Type: image/png\r\n\r\n"
                )
            };
            let mut expected = header.into_bytes();
            let start = index * chunk;
            expected.extend_from_slice(&data[start..(start + chunk).min(data.len())]);
            expected.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
            assert_eq!(request.body, expected);
        }
        if oauth1 {
            assert_eq!(requests[3].body, b"command=FINALIZE&media_id=123");
        } else {
            assert_eq!(requests[3].url.path(), "/2/media/upload/123/finalize");
        }
        assert_eq!(requests[4].url.path(), "/2/tweets");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn processing_status_respects_dm_delay_and_post_ceiling() {
    use std::{
        sync::{Arc, Mutex},
        time::{Duration, Instant},
    };
    for (direct, oauth1) in [(true, false), (true, true), (false, false)] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/2/media/upload/initialize"))
            .and(body_json(json!({"media_type":"video/mp4","total_bytes":7,"media_category":if direct { "dm_video" } else { "tweet_video" }})))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":{"id":"123"}})))
            .expect(1).mount(&server).await;
        Mock::given(method("POST"))
            .and(path("/2/media/upload/123/append"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({})))
            .expect(1)
            .mount(&server)
            .await;
        let instants = Arc::new(Mutex::new(Vec::new()));
        let finalize_times = instants.clone();
        Mock::given(method("POST"))
            .and(path("/2/media/upload/123/finalize"))
            .respond_with(move |_: &wiremock::Request| {
                finalize_times.lock().unwrap().push(Instant::now());
                ResponseTemplate::new(200).set_body_json(
                    json!({"data":{"processing_info":{"state":"pending","check_after_secs":6}}}),
                )
            })
            .expect(1)
            .mount(&server)
            .await;
        let status_times = instants.clone();
        Mock::given(method("GET"))
            .and(path("/2/media/upload"))
            .respond_with(move |request: &wiremock::Request| {
                assert_eq!(request.url.query(), Some("media_id=123"));
                status_times.lock().unwrap().push(Instant::now());
                ResponseTemplate::new(200)
                    .set_body_json(json!({"data":{"processing_info":{"state":"succeeded"}}}))
            })
            .expect(1)
            .mount(&server)
            .await;
        let (route, expected, response) = if direct {
            (
                "/2/dm_conversations/with/1/messages",
                json!({"text":"hello","attachments":[{"media_id":"123"}]}),
                json!({"data":{"dm_event_id":"7"}}),
            )
        } else {
            (
                "/2/tweets",
                json!({"text":"hello","media":{"media_ids":["123"]}}),
                json!({"data":{"id":"7"}}),
            )
        };
        Mock::given(method("POST"))
            .and(path(route))
            .and(body_json(expected))
            .respond_with(ResponseTemplate::new(200).set_body_json(response))
            .expect(1)
            .mount(&server)
            .await;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let file = root.join("a.mp4");
        std::fs::write(&file, b"fixture").unwrap();
        let argument = serde_json::to_string(file.to_str().unwrap()).unwrap();
        let field = if direct {
            "createDirectMessage(participantId: \"1\", text: \"hello\""
        } else {
            "createPost(text: \"hello\""
        };
        let document = format!(
            "mutation {{ {field}, attachments: [{{kind: \"video\", filePath: {argument}}}]) {{ id }} }}"
        );
        let output = invoke_case(&server, &document, &root, oauth1);
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let elapsed = {
            let times = instants.lock().unwrap();
            assert_eq!(times.len(), 2);
            times[1].duration_since(times[0])
        };
        if direct {
            assert!(
                elapsed >= Duration::from_secs(6),
                "DM STATUS occurred early: {elapsed:?}; oauth1={oauth1}"
            );
            assert!(
                elapsed < Duration::from_secs(10),
                "DM STATUS was late: {elapsed:?}; oauth1={oauth1}"
            );
        } else {
            assert!(
                elapsed >= Duration::from_secs(5),
                "post STATUS occurred early: {elapsed:?}"
            );
            assert!(
                elapsed < Duration::from_secs(6),
                "post STATUS exceeded five-second ceiling: {elapsed:?}"
            );
        }
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 5);
        assert_eq!(requests[3].url.path(), "/2/media/upload");
        assert_eq!(requests[4].url.path(), route);
    }
}
