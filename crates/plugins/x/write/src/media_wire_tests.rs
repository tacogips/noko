//! Offline wire-level coverage of the production multipart upload path.

use super::*;
use url::Url;
use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};

struct Fixture {
    _dir: tempfile::TempDir,
    path: String,
    roots: String,
}

impl Fixture {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let path = root.join("fixture.png");
        std::fs::write(&path, b"synthetic\0media\xff").unwrap();
        Self {
            path: path.to_str().unwrap().into(),
            roots: serde_json::to_string(&[root.to_str().unwrap()]).unwrap(),
            _dir: dir,
        }
    }

    fn mutation(&self, field: &str, extra: Value) -> MediaMutation {
        let mut args: BTreeMap<String, Value> = serde_json::from_value(extra).unwrap();
        args.insert("filePath".into(), json!(self.path));
        MediaMutation::new(field, args).unwrap()
    }

    async fn execute(
        &self,
        mutation: &MediaMutation,
        server: &MockServer,
    ) -> Result<Value, XErrorCode> {
        let origin = server.uri();
        let url = Url::parse(&origin).unwrap();
        assert_eq!(url.scheme(), "http");
        assert!(
            url.host_str()
                .unwrap()
                .parse::<std::net::IpAddr>()
                .unwrap()
                .is_loopback()
        );
        mutation
            .execute(
                Some(&self.roots),
                &origin,
                "synthetic-token",
                Duration::from_secs(5),
            )
            .await
    }
}

#[tokio::test]
async fn multipart_upload_and_append_use_production_wire_format() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(json!({"data":{"id":"synthetic-id"}})),
        )
        .expect(3)
        .mount(&server)
        .await;
    let fixture = Fixture::new();
    for (field, args) in [
        (
            "uploadMedia",
            json!({"mediaCategory":"tweet_image","mediaType":"image/png","shared":true,"additionalOwners":["owner-1","owner-2"]}),
        ),
        (
            "appendMediaUpload",
            json!({"mediaId":"id 1","segmentIndex":2}),
        ),
        (
            "appendChatMediaUpload",
            json!({"id":"chat-1","conversationId":"conversation-1","mediaHashKey":"synthetic-hash","segmentIndex":3}),
        ),
    ] {
        assert_eq!(
            fixture
                .execute(&fixture.mutation(field, args), &server)
                .await
                .unwrap(),
            json!({"ok":true,"payload":{"data":{"id":"synthetic-id"}}})
        );
    }
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 3);
    for (request, (path, fields)) in requests.iter().zip([
        (
            "/2/media/upload",
            vec![
                ("media_category", "tweet_image"),
                ("media_type", "image/png"),
                ("shared", "true"),
                ("additional_owners", "owner-1,owner-2"),
            ],
        ),
        (
            "/2/media/upload/id%201/append",
            vec![("segment_index", "2")],
        ),
        (
            "/2/chat/media/upload/chat-1/append",
            vec![
                ("conversation_id", "conversation-1"),
                ("media_hash_key", "synthetic-hash"),
                ("segment_index", "3"),
            ],
        ),
    ]) {
        assert_eq!(request.method, http::Method::POST);
        assert_eq!(request.url.path(), path);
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
        assert!(!boundary.is_empty());
        let mut expected = Vec::new();
        for (name, value) in fields {
            expected.extend_from_slice(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n").as_bytes());
        }
        expected.extend_from_slice(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"media\"; filename=\"fixture.png\"\r\nContent-Type: image/png\r\n\r\n").as_bytes());
        expected.extend_from_slice(b"synthetic\0media\xff");
        expected.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
        assert_eq!(request.body, expected);
    }
}

#[tokio::test]
async fn response_errors_and_limits_do_not_retry_mutations() {
    for (status, body, expected) in [
        (401, Vec::new(), XErrorCode::AuthInvalid),
        (403, Vec::new(), XErrorCode::PermissionDenied),
        (404, Vec::new(), XErrorCode::ResourceNotFound),
        (409, Vec::new(), XErrorCode::Conflict),
        (429, Vec::new(), XErrorCode::RateLimited),
        (500, Vec::new(), XErrorCode::UpstreamFailure),
        (302, Vec::new(), XErrorCode::UpstreamFailure),
        (200, b"not-json".to_vec(), XErrorCode::UpstreamFailure),
        (
            200,
            vec![b' '; 1024 * 1024 + 1],
            XErrorCode::UpstreamFailure,
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(status).set_body_bytes(body))
            .expect(1)
            .mount(&server)
            .await;
        let fixture = Fixture::new();
        let mutation = fixture.mutation("uploadMedia", json!({"mediaCategory":"tweet_image"}));
        assert_eq!(
            fixture.execute(&mutation, &server).await.unwrap_err(),
            expected
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test]
async fn empty_success_body_is_accepted() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(204))
        .expect(1)
        .mount(&server)
        .await;
    let fixture = Fixture::new();
    let mutation = fixture.mutation("uploadMedia", json!({"mediaCategory":"tweet_image"}));
    assert_eq!(
        fixture.execute(&mutation, &server).await.unwrap(),
        json!({"ok":true,"payload":{}})
    );
}

#[tokio::test]
async fn redirect_is_not_followed_or_retried() {
    let destination = MockServer::start().await;
    let destination_url = Url::parse(&destination.uri()).unwrap();
    assert_eq!(destination_url.scheme(), "http");
    assert!(
        destination_url
            .host_str()
            .unwrap()
            .parse::<std::net::IpAddr>()
            .unwrap()
            .is_loopback()
    );
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(ResponseTemplate::new(302).insert_header("Location", destination.uri()))
        .expect(1)
        .mount(&server)
        .await;
    let fixture = Fixture::new();
    let mutation = fixture.mutation("uploadMedia", json!({"mediaCategory":"tweet_image"}));
    assert_eq!(
        fixture.execute(&mutation, &server).await.unwrap_err(),
        XErrorCode::UpstreamFailure
    );
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
    assert!(destination.received_requests().await.unwrap().is_empty());
}
