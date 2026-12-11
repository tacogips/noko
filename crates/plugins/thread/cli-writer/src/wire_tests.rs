use super::*;
use http::{Request, Uri};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

async fn invoke(server: &MockServer, args: &[&str]) -> Result<String, String> {
    let args: Vec<String> = args.iter().map(|s| (*s).into()).collect();
    let mut env = EnvMap::new();
    if let Some(redirect) = args
        .iter()
        .find_map(|arg| arg.strip_prefix("--redirect-uri="))
    {
        env.insert("NOKO_THREADS_REDIRECT_URI".into(), redirect.into());
    }
    run_with_request_map(&args, &env, |mut request: Request<bytes::Bytes>| {
        assert_eq!(request.uri().scheme_str(), Some("https"));
        assert_eq!(request.uri().host(), Some("graph.threads.com"));
        let path = request.uri().path_and_query().unwrap().as_str();
        *request.uri_mut() = format!("{}{path}", server.uri()).parse::<Uri>().unwrap();
        request
    })
    .await
}

#[tokio::test]
async fn create_then_publish_uses_returned_container_and_redacts_output() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/v1.0/account-123/threads"))
        .respond_with(ResponseTemplate::new(200).set_body_string(r#"{"id":"container-456"}"#))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/v1.0/account-123/threads_publish"))
        .respond_with(ResponseTemplate::new(200).set_body_string(
            r#"{"id":"post-789","access_token":"returned-secret","message":"invented/token"}"#,
        ))
        .expect(1)
        .mount(&server)
        .await;
    let created = invoke(
        &server,
        &[
            "create",
            "--user-id=account-123",
            "--media-type=TEXT",
            "--text=hello & world",
            "--access-token=invented/token",
        ],
    )
    .await
    .unwrap();
    let id = serde_json::from_str::<serde_json::Value>(&created).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let published = invoke(
        &server,
        &[
            "publish",
            "--user-id=account-123",
            &format!("--creation-id={id}"),
            "--access-token=invented/token",
        ],
    )
    .await
    .unwrap();
    assert!(!published.contains("returned-secret"));
    assert!(!published.contains("invented/token"));
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 2);
    assert_eq!(requests[0].url.path(), "/v1.0/account-123/threads");
    assert_eq!(requests[1].url.path(), "/v1.0/account-123/threads_publish");
    for request in &requests {
        assert_eq!(request.url.query(), Some("access_token=invented%2Ftoken"));
        assert_eq!(
            request
                .headers
                .get("content-type")
                .unwrap()
                .to_str()
                .unwrap(),
            "application/x-www-form-urlencoded"
        );
    }
    assert_eq!(requests[0].body, b"media_type=TEXT&text=hello+%26+world");
    assert_eq!(requests[1].body, b"creation_id=container-456");
}

#[tokio::test]
async fn token_grants_use_exact_wire_contract_and_return_tokens() {
    let server = MockServer::start().await;
    for (method_name, endpoint) in [
        ("POST", "/oauth/access_token"),
        ("GET", "/access_token"),
        ("GET", "/refresh_access_token"),
        ("GET", "/oauth/access_token"),
    ] {
        Mock::given(method(method_name))
            .and(path(endpoint))
            .respond_with(
                ResponseTemplate::new(200).set_body_string(r#"{"access_token":"new-token"}"#),
            )
            .expect(1)
            .mount(&server)
            .await;
    }
    let cases: &[(&[&str], &str, &str)] = &[
        (
            &[
                "oauth-exchange",
                "--client-id=app id",
                "--client-secret=secret/&",
                "--redirect-uri=https://example.test/cb?a=1&b=2",
                "--code=code/+",
                "--code-verifier=dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
            ],
            "",
            "client_id=app+id&client_secret=secret%2F%26&redirect_uri=https%3A%2F%2Fexample.test%2Fcb%3Fa%3D1%26b%3D2&code=code%2F%2B&code_verifier=dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk&grant_type=authorization_code",
        ),
        (
            &[
                "token-long-lived",
                "--client-secret=secret/&",
                "--short-lived-token=short/+",
            ],
            "grant_type=th_exchange_token&client_secret=secret%2F%26&access_token=short%2F%2B",
            "",
        ),
        (
            &["token-refresh", "--access-token=short/+"],
            "grant_type=th_refresh_token&access_token=short%2F%2B",
            "",
        ),
        (
            &[
                "app-token",
                "--client-id=app id",
                "--client-secret=secret/&",
            ],
            "grant_type=client_credentials&client_id=app+id&client_secret=secret%2F%26",
            "",
        ),
    ];
    for (args, query, body) in cases {
        assert!(invoke(&server, args).await.unwrap().contains("new-token"));
        let requests = server.received_requests().await.unwrap();
        let request = requests.last().unwrap();
        assert_eq!(request.url.query().unwrap_or(""), *query);
        assert_eq!(request.body, body.as_bytes());
        assert_eq!(
            request
                .headers
                .get("content-type")
                .unwrap()
                .to_str()
                .unwrap(),
            "application/x-www-form-urlencoded"
        );
    }
}

#[tokio::test]
async fn redirect_failure_and_response_limit_are_safe_at_cli_boundary() {
    for status in [302, 307, 400] {
        let server = MockServer::start().await;
        Mock::given(path("/v1.0/account-123/threads_publish"))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("Location", "/target")
                    .set_body_string("invented/token invented%2Ftoken"),
            )
            .expect(1)
            .mount(&server)
            .await;
        Mock::given(path("/target"))
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        let error = invoke(
            &server,
            &[
                "publish",
                "--user-id=account-123",
                "--creation-id=container",
                "--access-token=invented/token",
            ],
        )
        .await
        .unwrap_err();
        assert!(error.contains(&status.to_string()));
        assert!(!error.contains("invented"));
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
    let server = MockServer::start().await;
    Mock::given(path("/access_token"))
        .respond_with(
            ResponseTemplate::new(400).set_body_string("secret/& short/+ secret%2F%26 short%2F%2B"),
        )
        .expect(1)
        .mount(&server)
        .await;
    let error = invoke(
        &server,
        &[
            "token-long-lived",
            "--client-secret=secret/&",
            "--short-lived-token=short/+",
        ],
    )
    .await
    .unwrap_err();
    assert!(error.contains("400"));
    assert!(!error.contains("secret"));
    assert!(!error.contains("short"));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
    let server = MockServer::start().await;
    Mock::given(path("/v1.0/account-123/threads_publish"))
        .respond_with(ResponseTemplate::new(200).set_body_bytes(vec![b'x'; 4 * 1024 * 1024 + 1]))
        .expect(1)
        .mount(&server)
        .await;
    let error = invoke(
        &server,
        &[
            "publish",
            "--user-id=account-123",
            "--creation-id=container",
            "--access-token=invented/token",
        ],
    )
    .await
    .unwrap_err();
    assert!(!error.contains("invented"));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn token_response_retains_new_token_and_scrubs_input_credentials() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/oauth/access_token"))
        .respond_with(ResponseTemplate::new(200).set_body_string(
            r#"{"access_token":"newly-issued","echo":"before secret\u002fvalue after","encoded":"secret%2Fvalue"}"#,
        ))
        .expect(1)
        .mount(&server)
        .await;
    let output = invoke(
        &server,
        &[
            "oauth-exchange",
            "--client-id=app",
            "--client-secret=secret/value",
            "--redirect-uri=https://example.test/cb",
            "--code=code-value",
            "--code-verifier=dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
        ],
    )
    .await
    .unwrap();
    let value: serde_json::Value = serde_json::from_str(&output).unwrap();
    assert_eq!(value["access_token"], "newly-issued");
    assert!(!value.to_string().contains("secret/value"));
    assert!(!value.to_string().contains("secret%2Fvalue"));
    assert!(value.to_string().contains("[REDACTED]"));
}
