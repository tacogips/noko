use crate::{TEST_ORIGIN, cli_dispatch::dispatch};
use noko_plugin_youtube_core::YouTubeTransport;
use serde_json::json;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, header, method, path, query_param},
};

fn args(values: &[&str]) -> Vec<String> {
    values.iter().map(|v| (*v).to_owned()).collect()
}

#[tokio::test]
async fn dispatches_one_subscription_mutation_and_redacts_provider_error() {
    for failure in [false, true] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/youtube/v3/channels"))
            .and(query_param("part", "id"))
            .and(query_param("mine", "true"))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(json!({"items":[{"id":"owner"}]})),
            )
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(method("POST"))
            .and(path("/youtube/v3/subscriptions"))
            .and(query_param("part", "snippet"))
            .and(header("authorization", "Bearer synthetic-token"))
            .and(body_json(
                json!({"snippet":{"resourceId":{"kind":"youtube#channel","channelId":"target"}}}),
            ))
            .respond_with(if failure {
                ResponseTemplate::new(503).set_body_string("synthetic-token secret")
            } else {
                ResponseTemplate::new(200).set_body_string("{\"id\":\"result\"}")
            })
            .expect(1)
            .mount(&server)
            .await;
        let arguments = args(&[
            "insert",
            "--scope",
            "force-ssl",
            "--expected-channel",
            "owner",
            "--channel-id",
            "target",
        ]);
        assert!(crate::cli_dispatch::validate_args(&arguments).is_ok());
        let client = YouTubeTransport::default();
        let cancel = CancellationToken::new();
        let result = TEST_ORIGIN
            .scope(
                server.uri(),
                dispatch(&arguments, "synthetic-token", &client, &cancel),
            )
            .await;
        if failure {
            assert_eq!(result.unwrap_err(), "provider rejected write request");
        } else {
            assert_eq!(result.unwrap(), "{\"id\":\"result\"}");
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 2);
    }
}

#[tokio::test]
async fn rejects_undeclared_scope_without_network() {
    let arguments = args(&[
        "delete",
        "--scope",
        "readonly",
        "--expected-channel",
        "owner",
        "--subscription-id",
        "id",
    ]);
    assert_eq!(
        dispatch(
            &arguments,
            "synthetic-token",
            &YouTubeTransport::default(),
            &CancellationToken::new()
        )
        .await
        .unwrap_err(),
        "write scope and access token are required"
    );
}

#[tokio::test]
async fn dispatches_delete_privacy_and_caption() {
    for operation in ["delete", "video-privacy", "caption-upload"] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/youtube/v3/channels"))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(json!({"items":[{"id":"owner"}]})),
            )
            .expect(1)
            .mount(&server)
            .await;
        if operation != "delete" {
            Mock::given(method("GET"))
                .and(path("/youtube/v3/videos"))
                .and(query_param("id", "video"))
                .respond_with(ResponseTemplate::new(200).set_body_json(
                    json!({"items":[{"id":"video","snippet":{"channelId":"owner"}}]}),
                ))
                .expect(1)
                .mount(&server)
                .await;
        }
        match operation {
            "delete" => Mock::given(method("DELETE"))
                .and(path("/youtube/v3/subscriptions"))
                .and(query_param("id", "sub")),
            "video-privacy" => Mock::given(method("PUT"))
                .and(path("/youtube/v3/videos"))
                .and(query_param("part", "status"))
                .and(body_json(
                    json!({"id":"video","status":{"privacyStatus":"private"}}),
                )),
            _ => Mock::given(method("POST"))
                .and(path("/upload/youtube/v3/captions"))
                .and(query_param("uploadType", "multipart"))
                .and(query_param("part", "snippet")),
        }
        .and(header("authorization", "Bearer synthetic-token"))
        .respond_with(ResponseTemplate::new(200).set_body_string("{}"))
        .expect(1)
        .mount(&server)
        .await;
        let file = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(file.path(), b"WEBVTT\n").unwrap();
        let file_path = file.path().to_str().unwrap();
        let mut arguments = args(&[
            operation,
            "--scope",
            "force-ssl",
            "--expected-channel",
            "owner",
        ]);
        arguments.extend(match operation {
            "delete" => args(&["--subscription-id", "sub"]),
            "video-privacy" => args(&["--video-id", "video", "--privacy", "private"]),
            _ => args(&[
                "--video-id",
                "video",
                "--name",
                "English",
                "--language",
                "en",
                "--media-type",
                "text/vtt",
                "--file",
                file_path,
            ]),
        });
        let client = YouTubeTransport::default();
        let cancel = CancellationToken::new();
        assert_eq!(
            TEST_ORIGIN
                .scope(
                    server.uri(),
                    dispatch(&arguments, "synthetic-token", &client, &cancel)
                )
                .await
                .unwrap(),
            "{}"
        );
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), if operation == "delete" { 2 } else { 3 });
        if operation == "caption-upload" {
            let request = &requests[2];
            let content_type = request
                .headers
                .get("content-type")
                .unwrap()
                .to_str()
                .unwrap();
            let boundary = content_type
                .strip_prefix("multipart/related; boundary=")
                .unwrap();
            assert_eq!(
                String::from_utf8(request.body.clone()).unwrap(),
                format!(
                    "--{boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n{{\"snippet\":{{\"language\":\"en\",\"name\":\"English\",\"videoId\":\"video\"}}}}\r\n--{boundary}\r\nContent-Type: text/vtt\r\n\r\nWEBVTT\n\r\n--{boundary}--\r\n"
                )
            );
        }
    }
}

#[tokio::test]
async fn cancellation_prevents_mutation() {
    let server = MockServer::start().await;
    let arguments = args(&[
        "insert",
        "--scope",
        "force-ssl",
        "--expected-channel",
        "owner",
        "--channel-id",
        "target",
    ]);
    let client = YouTubeTransport::default();
    let cancel = CancellationToken::new();
    cancel.cancel();
    let result = TEST_ORIGIN
        .scope(
            server.uri(),
            dispatch(&arguments, "synthetic-token", &client, &cancel),
        )
        .await;
    assert_eq!(result.unwrap_err(), "write request failed");
    assert!(
        server
            .received_requests()
            .await
            .unwrap()
            .iter()
            .all(|request| request.method.as_str() != "POST")
    );
}
#[tokio::test]
async fn caption_rejects_unusable_files_before_provider_requests() {
    let server = MockServer::start().await;
    let dir = tempfile::tempdir().unwrap();
    let oversized = dir.path().join("oversized.vtt");
    std::fs::File::create(&oversized)
        .unwrap()
        .set_len(crate::CAPTION_SIZE_LIMIT + 1)
        .unwrap();
    let client = YouTubeTransport::default();
    let cancel = CancellationToken::new();

    for (file, expected) in [
        (dir.path(), "cannot read caption file"),
        (oversized.as_path(), "caption file exceeds size limit"),
    ] {
        let arguments = args(&[
            "caption-upload",
            "--scope",
            "force-ssl",
            "--expected-channel",
            "owner",
            "--video-id",
            "video",
            "--name",
            "English",
            "--language",
            "en",
            "--media-type",
            "text/vtt",
            "--file",
            file.to_str().unwrap(),
        ]);
        let result = TEST_ORIGIN
            .scope(
                server.uri(),
                dispatch(&arguments, "synthetic-token", &client, &cancel),
            )
            .await;
        assert_eq!(result, Err(expected));
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn video_upload_dispatches_resumable_session_and_maps_failures() {
    for failure in [false, true] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/youtube/v3/channels"))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(json!({"items":[{"id":"owner"}]})),
            )
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(method("POST"))
            .and(path("/upload/youtube/v3/videos"))
            .respond_with(ResponseTemplate::new(200).insert_header(
                "location",
                "https://www.googleapis.com/upload/youtube/v3/videos?upload_id=synthetic",
            ))
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(method("PUT"))
            .and(path("/upload/youtube/v3/videos"))
            .and(header("content-range", "bytes 0-2/3"))
            .respond_with(if failure {
                ResponseTemplate::new(503).set_body_string("sensitive provider detail")
            } else {
                ResponseTemplate::new(200).set_body_string("{\"id\":\"video\"}")
            })
            .expect(1)
            .mount(&server)
            .await;
        let file = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(file.path(), b"abc").unwrap();
        let file_name = file.path().to_str().unwrap();
        let arguments = args(&[
            "video-upload",
            "--scope",
            "force-ssl",
            "--expected-channel",
            "owner",
            "--title",
            "title",
            "--media-type",
            "video/mp4",
            "--file",
            file_name,
        ]);
        let result = TEST_ORIGIN
            .scope(
                server.uri(),
                dispatch(
                    &arguments,
                    "synthetic-token",
                    &YouTubeTransport::default(),
                    &CancellationToken::new(),
                ),
            )
            .await;
        if failure {
            assert_eq!(result.unwrap_err(), "write request failed");
        } else {
            assert_eq!(result.unwrap(), "{\"id\":\"video\"}");
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 3);
    }
}

#[tokio::test]
async fn video_upload_rejects_invalid_files_and_options_before_network() {
    let directory = tempfile::tempdir().unwrap();
    let name = directory.path().to_str().unwrap();
    let arguments = args(&[
        "video-upload",
        "--scope",
        "force-ssl",
        "--expected-channel",
        "owner",
        "--title",
        "title",
        "--media-type",
        "video/mp4",
        "--file",
        name,
    ]);
    assert_eq!(
        dispatch(
            &arguments,
            "token",
            &YouTubeTransport::default(),
            &CancellationToken::new()
        )
        .await
        .unwrap_err(),
        "cannot read video file"
    );
}
