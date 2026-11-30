use serde_json::{Value, json};
use std::process::{Command, Output};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_json, header, method, path},
};

fn invoke(server: &MockServer, document: &str) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
        .args(["graphql", "query", document, "--json", "--retry", "3"])
        .env("X_GW_TOKEN", "synthetic-token")
        .env("NOKO_X_API_BASE_URL", server.uri())
        .output()
        .unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn article_draft_plain_and_rich_use_exact_requests_and_projection() {
    let rich = json!({"blocks":[{"key":"a","text":"Bold","type":"unstyled","inline_style_ranges":[{"offset":0,"length":4,"style":"BOLD"}],"entity_ranges":[],"data":{}}]});
    let mut expected_rich = rich.clone();
    expected_rich["entities"] = json!([]);
    let cases = [
        (
            r#"mutation { createArticleDraft(title: "Draft", text: "Body") { id title } }"#
                .to_owned(),
            json!({"blocks":[{"key":"xgw0","text":"Body","type":"unstyled","inline_style_ranges":[],"entity_ranges":[],"data":{}}],"entities":[]}),
        ),
        (
            format!(
                "mutation {{ createArticleDraft(title: \"Draft\", text: \"ignored\", contentStateJSON: {}) {{ id title }} }}",
                serde_json::to_string(&rich.to_string()).unwrap()
            ),
            expected_rich,
        ),
    ];
    for (document, content) in cases {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/2/articles/draft"))
            .and(header("authorization", "Bearer synthetic-token"))
            .and(body_json(json!({"title":"Draft", "content_state":content})))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(json!({"data":{"id":"123","title":"Draft","extra":"ignored"}})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let output = invoke(&server, &document);
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stdout)
        );
        let response: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(
            response["data"]["data"]["createArticleDraft"],
            json!({"id":"123","title":"Draft"})
        );
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn publish_escapes_id_projects_post_id_and_never_retries() {
    for status in [200, 307, 500] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/2/articles/a%2Fb/publish"))
            .and(body_json(json!({})))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", format!("{}/redirect", server.uri()))
                    .set_body_json(json!({"data":{"post_id":"456"}})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let output = invoke(
            &server,
            r#"mutation { publishArticle(articleId: "a/b") { postId } }"#,
        );
        assert_eq!(output.status.success(), status == 200);
        if status == 200 {
            let response: Value = serde_json::from_slice(&output.stdout).unwrap();
            assert_eq!(
                response["data"]["data"]["publishArticle"],
                json!({"postId":"456"})
            );
        }
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn invalid_article_input_rejected_before_network() {
    let server = MockServer::start().await;
    for document in [
        r#"mutation { createArticleDraft(title: "Draft") { id } }"#,
        r#"mutation { createArticleDraft(title: "Draft", contentStateJSON: "{\"blocks\":[]}") { id } }"#,
        r#"mutation { createArticleDraft(title: "Draft", text: "x", extra: "y") { id } }"#,
        r#"mutation { publishArticle(articleId: "..") { postId } }"#,
        r#"mutation { publishArticle(articleId: "1") { title } }"#,
    ] {
        let output = invoke(&server, document);
        assert_eq!(output.status.code(), Some(2), "{document}");
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}
