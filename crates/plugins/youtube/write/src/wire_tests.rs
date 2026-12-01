use super::{
    TEST_ORIGIN,
    caption::{CaptionUpload, insert_caption},
    privacy::set_privacy,
    subscriptions::{SubscriptionMutation, mutate_subscription},
    upload::{VideoUpload, upload_video},
};
use noko_plugin_youtube_core::{YouTubeScope, YouTubeTransport, models::PrivacyStatus};
use serde_json::json;
use tokio_util::sync::CancellationToken;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, header, method, path, query_param},
};

const TOKEN: &str = "invented-wire-token";

async fn channel(server: &MockServer) {
    Mock::given(method("GET"))
        .and(path("/youtube/v3/channels"))
        .and(query_param("part", "id"))
        .and(query_param("mine", "true"))
        .and(header("authorization", "Bearer invented-wire-token"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"items":[{"id":"channel"}]})))
        .expect(1)
        .mount(server)
        .await;
}
async fn owner(server: &MockServer) {
    channel(server).await;
    Mock::given(method("GET"))
        .and(path("/youtube/v3/videos"))
        .and(query_param("part", "snippet"))
        .and(query_param("id", "video+ /"))
        .and(header("authorization", "Bearer invented-wire-token"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(
                json!({"items":[{"id":"video+ /","snippet":{"channelId":"channel"}}]}),
            ),
        )
        .expect(1)
        .mount(server)
        .await;
}

#[tokio::test]
async fn subscription_wire_insert_and_delete() {
    for delete in [false, true] {
        let server = MockServer::start().await;
        channel(&server).await;
        let base = Mock::given(path("/youtube/v3/subscriptions"))
            .and(header("authorization", "Bearer invented-wire-token"));
        if delete {
            base.and(method("DELETE"))
                .and(query_param("id", "sub+ /"))
                .respond_with(ResponseTemplate::new(204))
                .expect(1)
                .mount(&server)
                .await;
        } else {
            base.and(method("POST")).and(query_param("part", "snippet"))
                .and(body_json(json!({"snippet":{"resourceId":{"kind":"youtube#channel","channelId":"target+ /"}}})))
                .respond_with(ResponseTemplate::new(200).set_body_json(json!({"id":"invented-sub"}))).expect(1).mount(&server).await;
        }
        let mutation = if delete {
            SubscriptionMutation::Delete {
                subscription_id: "sub+ /",
            }
        } else {
            SubscriptionMutation::Insert {
                channel_id: "target+ /",
            }
        };
        let (status, body) = TEST_ORIGIN
            .scope(
                server.uri(),
                mutate_subscription(
                    &YouTubeTransport::default(),
                    TOKEN,
                    YouTubeScope::ForceSsl,
                    "channel",
                    mutation,
                    &CancellationToken::new(),
                ),
            )
            .await
            .unwrap();
        assert_eq!(status.as_u16(), if delete { 204 } else { 200 });
        if !delete {
            assert_eq!(
                serde_json::from_slice::<serde_json::Value>(&body).unwrap()["id"],
                "invented-sub"
            );
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 2);
    }
}

#[tokio::test]
async fn privacy_and_caption_wire() {
    for caption in [false, true] {
        let server = MockServer::start().await;
        owner(&server).await;
        if caption {
            Mock::given(method("POST"))
                .and(path("/upload/youtube/v3/captions"))
                .and(query_param("uploadType", "multipart"))
                .and(query_param("part", "snippet"))
                .and(header("authorization", "Bearer invented-wire-token"))
                .respond_with(ResponseTemplate::new(200).set_body_json(json!({"id":"caption-id"})))
                .expect(1)
                .mount(&server)
                .await;
        } else {
            Mock::given(method("PUT"))
                .and(path("/youtube/v3/videos"))
                .and(query_param("part", "status"))
                .and(header("authorization", "Bearer invented-wire-token"))
                .and(body_json(
                    json!({"id":"video+ /","status":{"privacyStatus":"private"}}),
                ))
                .respond_with(
                    ResponseTemplate::new(200).set_body_json(
                        json!({"id":"video+ /","status":{"privacyStatus":"private"}}),
                    ),
                )
                .expect(1)
                .mount(&server)
                .await;
        }
        let client = YouTubeTransport::default();
        let cancel = CancellationToken::new();
        let result = TEST_ORIGIN
            .scope(server.uri(), async {
                if caption {
                    insert_caption(
                        &client,
                        TOKEN,
                        YouTubeScope::ForceSsl,
                        &CaptionUpload {
                            expected_channel: "channel",
                            video_id: "video+ /",
                            name: "Invented",
                            language: "en",
                            media_type: "text/vtt",
                            data: b"WEBVTT\n",
                        },
                        &cancel,
                    )
                    .await
                } else {
                    set_privacy(
                        &client,
                        TOKEN,
                        YouTubeScope::ForceSsl,
                        "channel",
                        "video+ /",
                        PrivacyStatus::Private,
                        &cancel,
                    )
                    .await
                }
            })
            .await
            .unwrap();
        assert_eq!(result.0.as_u16(), 200);
        let response: serde_json::Value = serde_json::from_slice(&result.1).unwrap();
        assert_eq!(
            response["id"],
            if caption { "caption-id" } else { "video+ /" }
        );
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 3);
        if caption {
            let request = &requests[2];
            let ct = request
                .headers
                .get("content-type")
                .unwrap()
                .to_str()
                .unwrap();
            let boundary = ct.strip_prefix("multipart/related; boundary=").unwrap();
            let body = String::from_utf8(request.body.clone()).unwrap();
            assert_eq!(
                body,
                format!(
                    "--{boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n{{\"snippet\":{{\"language\":\"en\",\"name\":\"Invented\",\"videoId\":\"video+ /\"}}}}\r\n--{boundary}\r\nContent-Type: text/vtt\r\n\r\nWEBVTT\n\r\n--{boundary}--\r\n"
                )
            );
        }
    }
}

#[tokio::test]
async fn upload_session_and_media_wire() {
    let server = MockServer::start().await;
    channel(&server).await;
    Mock::given(method("POST"))
        .and(path("/upload/youtube/v3/videos"))
        .and(query_param("uploadType", "resumable"))
        .and(query_param("part", "snippet"))
        .and(header("authorization", "Bearer invented-wire-token"))
        .and(header("x-upload-content-length", "3"))
        .and(header("x-upload-content-type", "video/mp4"))
        .and(body_json(
            json!({"snippet":{"title":"Invented","description":"synthetic"}}),
        ))
        .respond_with(ResponseTemplate::new(200).insert_header(
            "location",
            "https://www.googleapis.com/upload/youtube/v3/videos?upload_id=synthetic%2Bvalue",
        ))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("PUT"))
        .and(path("/upload/youtube/v3/videos"))
        .and(query_param("upload_id", "synthetic+value"))
        .and(header("authorization", "Bearer invented-wire-token"))
        .and(header("content-range", "bytes 0-2/3"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"id":"video-id"})))
        .expect(1)
        .mount(&server)
        .await;
    let client = YouTubeTransport::default();
    let cancel = CancellationToken::new();
    let result = TEST_ORIGIN
        .scope(
            server.uri(),
            upload_video(
                &client,
                TOKEN,
                YouTubeScope::ForceSsl,
                &VideoUpload {
                    expected_channel: "channel",
                    title: "Invented",
                    description: "synthetic",
                    size: 3,
                    media_type: "video/mp4",
                },
                &mut &b"abc"[..],
                &cancel,
            ),
        )
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&result).unwrap()["id"],
        "video-id"
    );
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 3);
    assert_eq!(requests[2].body, b"abc");
}

#[tokio::test]
async fn ambiguous_mutation_is_dispatched_once() {
    let server = MockServer::start().await;
    channel(&server).await;
    Mock::given(method("DELETE"))
        .and(path("/youtube/v3/subscriptions"))
        .respond_with(ResponseTemplate::new(503).set_body_string("invented failure"))
        .expect(1)
        .mount(&server)
        .await;
    let result = TEST_ORIGIN
        .scope(
            server.uri(),
            mutate_subscription(
                &YouTubeTransport::default(),
                TOKEN,
                YouTubeScope::ForceSsl,
                "channel",
                SubscriptionMutation::Delete {
                    subscription_id: "invented",
                },
                &CancellationToken::new(),
            ),
        )
        .await
        .unwrap();
    assert_eq!(result.0.as_u16(), 503);
    assert_eq!(server.received_requests().await.unwrap().len(), 2);
}

#[tokio::test]
async fn oversized_mutation_response_is_bounded_and_error_is_redacted() {
    let server = MockServer::start().await;
    channel(&server).await;
    Mock::given(method("DELETE"))
        .and(path("/youtube/v3/subscriptions"))
        .respond_with(ResponseTemplate::new(503).set_body_bytes(vec![
            b'x';
            noko_plugin_youtube_core::RESPONSE_LIMIT
                + 1
        ]))
        .expect(1)
        .mount(&server)
        .await;
    let error = TEST_ORIGIN
        .scope(
            server.uri(),
            mutate_subscription(
                &YouTubeTransport::default(),
                TOKEN,
                YouTubeScope::ForceSsl,
                "channel",
                SubscriptionMutation::Delete {
                    subscription_id: "invented",
                },
                &CancellationToken::new(),
            ),
        )
        .await
        .unwrap_err();
    assert_eq!(error.to_string(), "provider request failed");
    assert!(!format!("{error:?}").contains(TOKEN));
    assert_eq!(server.received_requests().await.unwrap().len(), 2);
}

#[tokio::test]
async fn upload_rejects_untrusted_session_and_redacts_failure() {
    let server = MockServer::start().await;
    channel(&server).await;
    Mock::given(method("POST"))
        .and(path("/upload/youtube/v3/videos"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("location", "https://invalid.example/invented-wire-token"),
        )
        .expect(1)
        .mount(&server)
        .await;
    let client = YouTubeTransport::default();
    let cancel = CancellationToken::new();
    let error = TEST_ORIGIN
        .scope(
            server.uri(),
            upload_video(
                &client,
                TOKEN,
                YouTubeScope::ForceSsl,
                &VideoUpload {
                    expected_channel: "channel",
                    title: "Invented",
                    description: "",
                    size: 1,
                    media_type: "video/mp4",
                },
                &mut &b"x"[..],
                &cancel,
            ),
        )
        .await
        .unwrap_err();
    assert_eq!(error.to_string(), "invalid mutation request");
    assert!(!format!("{error:?}").contains(TOKEN));
    assert_eq!(server.received_requests().await.unwrap().len(), 2);
}

#[tokio::test]
async fn each_write_failure_is_dispatched_once() {
    for operation in ["insert", "privacy", "caption", "session", "chunk"] {
        let server = MockServer::start().await;
        if operation == "privacy" || operation == "caption" {
            owner(&server).await;
        } else {
            channel(&server).await;
        }
        if operation == "chunk" {
            Mock::given(method("POST"))
                .and(path("/upload/youtube/v3/videos"))
                .respond_with(ResponseTemplate::new(200).insert_header(
                    "location",
                    "https://www.googleapis.com/upload/youtube/v3/videos?upload_id=fixture",
                ))
                .expect(1)
                .mount(&server)
                .await;
        }
        let (verb, route) = match operation {
            "insert" => ("POST", "/youtube/v3/subscriptions"),
            "privacy" => ("PUT", "/youtube/v3/videos"),
            "caption" => ("POST", "/upload/youtube/v3/captions"),
            "session" => ("POST", "/upload/youtube/v3/videos"),
            _ => ("PUT", "/upload/youtube/v3/videos"),
        };
        Mock::given(method(verb))
            .and(path(route))
            .respond_with(ResponseTemplate::new(503).set_body_string("invented-error"))
            .expect(1)
            .mount(&server)
            .await;
        let client = YouTubeTransport::default();
        let cancel = CancellationToken::new();
        TEST_ORIGIN
            .scope(server.uri(), async {
                match operation {
                    "insert" => {
                        let result = mutate_subscription(
                            &client,
                            TOKEN,
                            YouTubeScope::ForceSsl,
                            "channel",
                            SubscriptionMutation::Insert {
                                channel_id: "invented",
                            },
                            &cancel,
                        )
                        .await
                        .unwrap();
                        assert_eq!(result.0.as_u16(), 503);
                    }
                    "privacy" => {
                        let result = set_privacy(
                            &client,
                            TOKEN,
                            YouTubeScope::ForceSsl,
                            "channel",
                            "video+ /",
                            PrivacyStatus::Private,
                            &cancel,
                        )
                        .await
                        .unwrap();
                        assert_eq!(result.0.as_u16(), 503);
                    }
                    "caption" => {
                        let result = insert_caption(
                            &client,
                            TOKEN,
                            YouTubeScope::ForceSsl,
                            &CaptionUpload {
                                expected_channel: "channel",
                                video_id: "video+ /",
                                name: "invented",
                                language: "en",
                                media_type: "text/vtt",
                                data: b"x",
                            },
                            &cancel,
                        )
                        .await
                        .unwrap();
                        assert_eq!(result.0.as_u16(), 503);
                    }
                    _ => {
                        let error = upload_video(
                            &client,
                            TOKEN,
                            YouTubeScope::ForceSsl,
                            &VideoUpload {
                                expected_channel: "channel",
                                title: "invented",
                                description: "",
                                size: 1,
                                media_type: "video/mp4",
                            },
                            &mut &b"x"[..],
                            &cancel,
                        )
                        .await
                        .unwrap_err();
                        assert_eq!(error.to_string(), "provider request failed");
                    }
                }
            })
            .await;
        assert_eq!(
            server.received_requests().await.unwrap().len(),
            if operation == "privacy" || operation == "caption" || operation == "chunk" {
                3
            } else {
                2
            }
        );
    }
}
