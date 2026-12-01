use super::*;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_string, header, method, path},
};

#[tokio::test]
async fn writer_executes_pinned_request_once_and_redacts_failures() {
    for status in [200, 307, 500] {
        let server = MockServer::start().await;
        let origin = url::Url::parse(&server.uri()).unwrap();
        assert_eq!(origin.scheme(), "http");
        assert_eq!(origin.host_str(), Some("127.0.0.1"));
        assert_eq!(origin.path(), "/");
        Mock::given(method("POST"))
            .and(path("/v26.0/123/replies"))
            .and(header("authorization", "Bearer fixture-token"))
            .and(header("content-type", "application/x-www-form-urlencoded"))
            .and(body_string("message=synthetic+reply"))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", "/unexpected")
                    .set_body_string(if status == 200 {
                        "{\"id\":\"fixture\"}"
                    } else {
                        "fixture-secret-provider-error"
                    }),
            )
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/unexpected"))
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        let writer = WriterService::new(LoginMode::Instagram, "fixture-token".into());
        let result = LOOPBACK_ORIGIN
            .scope(
                server.uri(),
                writer.execute(
                    Operation::ReplyComment,
                    "123",
                    serde_json::json!({"message": "synthetic reply"}),
                    &CancellationToken::new(),
                ),
            )
            .await;
        if status == 200 {
            assert_eq!(result.unwrap(), serde_json::json!({"id":"fixture"}));
        } else {
            assert_eq!(result, Err("TRANSPORT_FAILED"));
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}
