use serde_json::{Value, json};
use std::{
    fs,
    process::{Command, Output},
    time::Duration,
};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

fn invoke(server: &MockServer, input: &str, roots: Option<&str>, timeout: &str) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"));
    command
        .args([
            "graphql",
            "query",
            input,
            "--json",
            "--retry",
            "3",
            "--timeout-ms",
            timeout,
        ])
        .env("X_GW_TOKEN", "synthetic-token")
        .env("NOKO_X_API_BASE_URL", server.uri())
        .env_remove("NOKO_PLUGIN_ALLOWED_READ_ROOTS");
    if let Some(roots) = roots {
        command.env("NOKO_PLUGIN_ALLOWED_READ_ROOTS", roots);
    }
    command.output().unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn file_operations_send_exact_multipart_and_project_payload() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let file = root.join("sample.png");
    fs::write(&file, b"synthetic-bytes").unwrap();
    let roots = json!([root]).to_string();
    let file_arg = serde_json::to_string(file.to_str().unwrap()).unwrap();
    let cases = [
        (format!("mutation {{ uploadMedia(filePath: {file_arg}, mediaCategory: \"tweet_image\", mediaType: \"image/png\", shared: true, additionalOwners: [\"1\", \"2\"]) {{ ok payload }} }}"), "/2/media/upload", vec![("media_category", "tweet_image"), ("media_type", "image/png"), ("shared", "true"), ("additional_owners", "1,2")], "uploadMedia"),
        (json!({"query":"mutation M($path: String!, $segment: Int!) { appendMediaUpload(mediaId: \"123\", segmentIndex: $segment, filePath: $path) { ok payload } }", "variables":{"path":file,"segment":2}}).to_string(), "/2/media/upload/123/append", vec![("segment_index", "2")], "appendMediaUpload"),
        (format!("mutation {{ appendChatMediaUpload(id: \"5\", conversationId: \"6\", mediaHashKey: \"abc\", segmentIndex: 3, filePath: {file_arg}) {{ ok payload }} }}"), "/2/chat/media/upload/5/append", vec![("conversation_id", "6"), ("media_hash_key", "abc"), ("segment_index", "3")], "appendChatMediaUpload"),
    ];
    for (document, endpoint, fields, field) in cases {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path(endpoint))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":{"id":"99"}})))
            .expect(1)
            .mount(&server)
            .await;
        let output = invoke(&server, &document, Some(&roots), "30000");
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stdout)
        );
        let result: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(
            result["data"]["data"][field],
            json!({"ok":true,"payload":{"data":{"id":"99"}}})
        );
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 1);
        let request = &requests[0];
        assert_eq!(
            request
                .headers
                .get("authorization")
                .unwrap()
                .to_str()
                .unwrap(),
            "Bearer synthetic-token"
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
        let mut expected = Vec::new();
        for (name, value) in fields {
            expected.extend_from_slice(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n").as_bytes());
        }
        expected.extend_from_slice(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"media\"; filename=\"sample.png\"\r\nContent-Type: image/png\r\n\r\nsynthetic-bytes\r\n--{boundary}--\r\n").as_bytes());
        assert_eq!(request.body, expected);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn admission_size_duplicate_and_symlink_fail_before_network() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let file = root.join("sample.png");
    fs::write(&file, b"synthetic").unwrap();
    let huge = root.join("huge.png");
    fs::File::create(&huge)
        .unwrap()
        .set_len(512 * 1024 * 1024 + 1)
        .unwrap();
    let roots = json!([root]).to_string();
    let server = MockServer::start().await;
    let doc = |path: &std::path::Path| {
        format!(
            "mutation {{ uploadMedia(filePath: {}, mediaCategory: \"tweet_image\") {{ ok }} }}",
            serde_json::to_string(path.to_str().unwrap()).unwrap()
        )
    };
    assert_eq!(
        invoke(&server, &doc(&file), None, "30000").status.code(),
        Some(2)
    );
    assert_eq!(
        invoke(&server, &doc(&huge), Some(&roots), "30000")
            .status
            .code(),
        Some(2)
    );
    #[cfg(unix)]
    {
        let link = root.join("link.png");
        std::os::unix::fs::symlink(&file, &link).unwrap();
        assert_eq!(
            invoke(&server, &doc(&link), Some(&roots), "30000")
                .status
                .code(),
            Some(2)
        );
    }
    let duplicate = format!(
        "mutation {{ uploadMedia(filePath: {}, mediaCategory: \"a\", mediaCategory: \"b\") {{ ok }} }}",
        serde_json::to_string(file.to_str().unwrap()).unwrap()
    );
    assert_eq!(
        invoke(&server, &duplicate, Some(&roots), "30000")
            .status
            .code(),
        Some(2)
    );
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn media_redirect_and_timeout_do_not_retry() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let file = root.join("sample.png");
    fs::write(&file, b"synthetic").unwrap();
    let roots = json!([root]).to_string();
    let doc = format!(
        "mutation {{ uploadMedia(filePath: {}, mediaCategory: \"tweet_image\") {{ ok }} }}",
        serde_json::to_string(file.to_str().unwrap()).unwrap()
    );
    for slow in [false, true] {
        let server = MockServer::start().await;
        let response = if slow {
            ResponseTemplate::new(200).set_delay(Duration::from_millis(500))
        } else {
            ResponseTemplate::new(307)
                .insert_header("location", format!("{}/redirect", server.uri()))
        };
        Mock::given(method("POST"))
            .and(path("/2/media/upload"))
            .respond_with(response)
            .mount(&server)
            .await;
        let output = invoke(
            &server,
            &doc,
            Some(&roots),
            if slow { "100" } else { "30000" },
        );
        assert!(!output.status.success());
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}
