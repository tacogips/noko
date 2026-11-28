use noko_google_auth::{OAuthClient, OAuthClientError, SecretString};
use noko_oauth::{HttpTransport, OAuthError, TokenRequest, TokenResponse};
use std::{
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;

#[derive(Clone)]
enum Reply {
    Response(u16, Vec<u8>),
    Cancelled,
    TooLarge,
    Transport,
}
struct MockTransport {
    reply: Reply,
    requests: Mutex<Vec<TokenRequest>>,
}
impl HttpTransport for MockTransport {
    fn post_form<'a>(
        &'a self,
        request: TokenRequest,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>> {
        self.requests.lock().unwrap().push(request);
        let reply = self.reply.clone();
        Box::pin(async move {
            match reply {
                Reply::Response(status, body) => Ok(TokenResponse { status, body }),
                Reply::Cancelled => Err(OAuthError::Cancelled),
                Reply::TooLarge => Err(OAuthError::ResponseTooLarge),
                Reply::Transport => Err(OAuthError::Transport("sensitive transport error".into())),
            }
        })
    }
}
fn mock(reply: Reply) -> (Arc<MockTransport>, OAuthClient) {
    let transport = Arc::new(MockTransport {
        reply,
        requests: Mutex::new(Vec::new()),
    });
    let client = OAuthClient::new(transport.clone(), "https://example.invalid/token");
    (transport, client)
}
fn response(status: u16, body: &str) -> Reply {
    Reply::Response(status, body.as_bytes().to_vec())
}
fn expected_form(values: &[(&str, &str)]) -> Vec<(String, String)> {
    values
        .iter()
        .map(|(k, v)| ((*k).into(), (*v).into()))
        .collect()
}
fn assert_response(value: noko_google_auth::OAuthTokenResponse) {
    assert_eq!(value.access_token.expose_secret(), "access");
    assert_eq!(value.refresh_token.unwrap().expose_secret(), "refresh");
    assert_eq!(value.expires_in, Some(3600));
    assert_eq!(value.scope.as_deref(), Some("scope"));
    assert_eq!(value.token_type.as_deref(), Some("Bearer"));
}
#[tokio::test]
async fn all_grants_submit_expected_forms_and_parse_tokens() {
    let (transport, client) = mock(response(
        200,
        r#"{"access_token":"access","refresh_token":"refresh","expires_in":3600,"scope":"scope","token_type":"Bearer"}"#,
    ));
    let secret = SecretString::new("client-secret");
    assert_response(
        client
            .exchange_code(
                "client",
                &secret,
                &SecretString::new("the-code"),
                "https://example.invalid/callback",
                &SecretString::new("verifier"),
                CancellationToken::new(),
            )
            .await
            .unwrap(),
    );
    assert_response(
        client
            .refresh_token(
                "client",
                &secret,
                &SecretString::new("refresh-value"),
                CancellationToken::new(),
            )
            .await
            .unwrap(),
    );
    assert_response(
        client
            .exchange_jwt_assertion(
                &SecretString::new("jwt-assertion"),
                CancellationToken::new(),
            )
            .await
            .unwrap(),
    );
    let requests = transport.requests.lock().unwrap();
    assert_eq!(requests.len(), 3);
    assert!(
        requests
            .iter()
            .all(|r| r.url == "https://example.invalid/token" && r.accept_json)
    );
    assert_eq!(
        requests[0].form,
        expected_form(&[
            ("grant_type", "authorization_code"),
            ("client_id", "client"),
            ("client_secret", "client-secret"),
            ("code", "the-code"),
            ("redirect_uri", "https://example.invalid/callback"),
            ("code_verifier", "verifier")
        ])
    );
    assert_eq!(
        requests[1].form,
        expected_form(&[
            ("grant_type", "refresh_token"),
            ("client_id", "client"),
            ("client_secret", "client-secret"),
            ("refresh_token", "refresh-value")
        ])
    );
    assert_eq!(
        requests[2].form,
        expected_form(&[
            ("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"),
            ("assertion", "jwt-assertion")
        ])
    );
}
async fn refresh(client: &OAuthClient) -> OAuthClientError {
    client
        .refresh_token(
            "client",
            &SecretString::new("secret"),
            &SecretString::new("refresh"),
            CancellationToken::new(),
        )
        .await
        .unwrap_err()
}
#[tokio::test]
async fn rejection_and_error_variants_are_mapped() {
    let (_, client) = mock(response(
        400,
        r#"{"error":"invalid_client","error_description":"The OAuth client was not found."}"#,
    ));
    match refresh(&client).await {
        OAuthClientError::ProviderRejected(detail) => {
            assert_eq!(detail.oauth_error, "invalid_client");
            assert!(detail.diagnostic.contains("OAuth client"));
            assert_eq!(detail.status, 400);
        }
        other => panic!("unexpected {other:?}"),
    }
    let (_, client) = mock(response(500, "provider unavailable"));
    match refresh(&client).await {
        OAuthClientError::ProviderRejected(detail) => {
            assert!(detail.diagnostic.contains("provider unavailable"))
        }
        other => panic!("unexpected {other:?}"),
    }
    let (_, client) = mock(Reply::Cancelled);
    assert!(matches!(
        refresh(&client).await,
        OAuthClientError::Cancelled
    ));
    let (_, client) = mock(Reply::TooLarge);
    assert!(matches!(
        refresh(&client).await,
        OAuthClientError::ResponseTooLarge
    ));
    let (_, client) = mock(Reply::Response(400, vec![b'x'; 1_048_577]));
    assert!(matches!(
        refresh(&client).await,
        OAuthClientError::ResponseTooLarge
    ));
    let (_, client) = mock(response(200, "bad JSON"));
    assert!(matches!(
        refresh(&client).await,
        OAuthClientError::InvalidResponse(_)
    ));
    let (_, client) = mock(Reply::Transport);
    assert!(matches!(
        refresh(&client).await,
        OAuthClientError::Transport(_)
    ));
}
fn assert_scrubbed(error: &OAuthClientError, secrets: &[&str]) {
    for output in [format!("{error}"), format!("{error:?}")] {
        assert!(output.contains("[REDACTED]"));
        for secret in secrets {
            assert!(!output.contains(secret), "secret appeared in error output");
            assert!(
                !output.contains(&noko_oauth::percent_encode_rfc3986(secret)),
                "encoded secret appeared in error output"
            );
        }
    }
}
#[tokio::test]
async fn secrets_and_percent_encoded_forms_are_scrubbed_for_each_grant() {
    let code_secrets = ["client secret/+", "code secret/+", "verifier secret/+"];
    let body = format!(
        "error: {} {} {} {} {} {}",
        code_secrets[0],
        noko_oauth::percent_encode_rfc3986(code_secrets[0]),
        code_secrets[1],
        noko_oauth::percent_encode_rfc3986(code_secrets[1]),
        code_secrets[2],
        noko_oauth::percent_encode_rfc3986(code_secrets[2])
    );
    let (_, client) = mock(response(400, &body));
    let err = client
        .exchange_code(
            "client",
            &SecretString::new(code_secrets[0]),
            &SecretString::new(code_secrets[1]),
            "https://example.invalid",
            &SecretString::new(code_secrets[2]),
            CancellationToken::new(),
        )
        .await
        .unwrap_err();
    assert_scrubbed(&err, &code_secrets);
    let refresh_secrets = ["client secret/+", "refresh secret/+"];
    let body = format!(
        "{} {} {} {}",
        refresh_secrets[0],
        noko_oauth::percent_encode_rfc3986(refresh_secrets[0]),
        refresh_secrets[1],
        noko_oauth::percent_encode_rfc3986(refresh_secrets[1])
    );
    let (_, client) = mock(response(400, &body));
    let err = client
        .refresh_token(
            "client",
            &SecretString::new(refresh_secrets[0]),
            &SecretString::new(refresh_secrets[1]),
            CancellationToken::new(),
        )
        .await
        .unwrap_err();
    assert_scrubbed(&err, &refresh_secrets);
    let assertion = "jwt secret/+";
    let body = format!(
        "{} {}",
        assertion,
        noko_oauth::percent_encode_rfc3986(assertion)
    );
    let (_, client) = mock(response(400, &body));
    let err = client
        .exchange_jwt_assertion(&SecretString::new(assertion), CancellationToken::new())
        .await
        .unwrap_err();
    assert_scrubbed(&err, &[assertion]);
}
