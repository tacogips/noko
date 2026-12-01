use super::*;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path, query_param},
};

const ID: &str = "00000000-0000-4000-8000-000000000001";
const CHILD: &str = "00000000-0000-4000-8000-000000000002";
const TOKEN: &str = "fabricated-notion-token";

#[tokio::test]
async fn find_child_page_dispatches_paginated_authenticated_requests() {
    let server = MockServer::start().await;
    let endpoint = format!("/v1/blocks/{ID}/children");
    Mock::given(method("GET"))
        .and(path(&endpoint))
        .and(header("authorization", format!("Bearer {TOKEN}")))
        .and(header("notion-version", noko_plugin_notion_core::NOTION_VERSION))
        .and(query_param("page_size", "100"))
        .and(query_param("start_cursor", "synthetic-cursor"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "results": [{"id": CHILD, "type": "child_page", "child_page": {"title": "Fabricated title"}}],
            "has_more": false
        })))
        .expect(1)
        .mount(&server).await;
    Mock::given(method("GET"))
        .and(path(&endpoint))
        .and(header("authorization", format!("Bearer {TOKEN}")))
        .and(header(
            "notion-version",
            noko_plugin_notion_core::NOTION_VERSION,
        ))
        .and(query_param("page_size", "100"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "results": [], "has_more": true, "next_cursor": "synthetic-cursor"
        })))
        .expect(1)
        .mount(&server)
        .await;
    let args = json!({"parentId": ID, "title": "Fabricated title"});
    let result = read_operation_with(
        "findChildPage",
        args.as_object().unwrap(),
        TOKEN,
        &Destinations {
            loopback: Some(server.uri()),
        },
    )
    .await
    .unwrap();
    assert_eq!(result, json!({"id": CHILD, "found": true}));
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 2);
    assert_eq!(
        requests[0]
            .url
            .query_pairs()
            .filter(|(k, _)| k == "start_cursor")
            .count(),
        0
    );
}

#[tokio::test]
async fn download_dispatch_fetches_native_file_without_notion_credentials() {
    for (operation, kind, bytes) in [
        ("downloadBlockFile", "file", b"fabricated bytes".as_slice()),
        (
            "downloadBlockImage",
            "image",
            b"\x89PNG\r\n\x1a\nsynthetic".as_slice(),
        ),
    ] {
        let server = MockServer::start().await;
        let block = json!({"id": ID, "object": "block", "type": kind,
            kind: {"type": "file", "file": {"url": "https://prod-files-secure.s3.us-west-2.amazonaws.com/synthetic?signature=fabricated"}}});
        Mock::given(method("GET"))
            .and(path(format!("/v1/blocks/{ID}")))
            .and(header("authorization", format!("Bearer {TOKEN}")))
            .and(header(
                "notion-version",
                noko_plugin_notion_core::NOTION_VERSION,
            ))
            .respond_with(ResponseTemplate::new(200).set_body_json(block))
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/synthetic"))
            .and(query_param("signature", "fabricated"))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(bytes.to_vec()))
            .expect(1)
            .mount(&server)
            .await;
        let args = json!({"id": ID});
        let result = read_operation_with(
            operation,
            args.as_object().unwrap(),
            TOKEN,
            &Destinations {
                loopback: Some(server.uri()),
            },
        )
        .await
        .unwrap();
        assert_eq!(result["blockId"], ID);
        assert_eq!(result["byteCount"], bytes.len());
        if kind == "image" {
            assert_eq!(result["contentType"], "image/png");
        }
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 2);
        assert!(!requests[1].headers.contains_key("authorization"));
    }
}
