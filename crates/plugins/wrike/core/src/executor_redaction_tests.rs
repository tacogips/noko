use super::*;
use proptest::prelude::*;

#[test]
fn json_and_download_fail_closed_when_secret_cannot_be_preserved() {
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret("null");
    assert!(matches!(
        scrub_response_value(&redactor, &Value::Null),
        Err(ExecutorError::Redaction(_))
    ));
    assert!(matches!(
        ensure_safe_download(&redactor, b"binary\xffnull"),
        Err(ExecutorError::Redaction(_))
    ));
    assert!(matches!(
        ensure_safe_download(&redactor, b"binary\xffprefix %6Eull suffix"),
        Err(ExecutorError::Redaction(_))
    ));
    assert!(matches!(
        ensure_safe_download(&redactor, br#"{"value":"\u006eull"}"#),
        Err(ExecutorError::Redaction(_))
    ));
    assert!(ensure_safe_download(&redactor, b"binary\xffsafe").is_ok());
}

#[test]
fn scalar_secrets_and_overlapping_tokens_fail_closed_or_scrub() {
    for (secret, value) in [("null", json!(null)), ("0", json!(0)), ("1", json!(1))] {
        let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
        redactor.register_exact_secret(secret);
        assert!(matches!(
            scrub_response_value(&redactor, &value),
            Err(ExecutorError::Redaction(_))
        ));
    }
    let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
    redactor.register_exact_secret("aba");
    redactor.register_exact_secret("bab");
    let clean = scrub_response_value(&redactor, &json!({"data": "prefix ababa suffix"}))
        .unwrap()
        .to_string();
    assert!(!clean.contains("aba"));
    assert!(!clean.contains("bab"));
}

#[test]
fn response_redacts_original_and_refreshed_bearer_tokens() {
    let request = |token: &str| {
        Request::builder()
            .header(AUTHORIZATION, format!("Bearer {token}"))
            .body(Bytes::new())
            .unwrap()
    };
    let redactor = response_redactor(&request("original"), &request("refreshed"));
    let clean =
        scrub_response_value(&redactor, &json!({"value": "originalrefreshedoriginal"})).unwrap();
    let serialized = clean.to_string();
    assert!(!serialized.contains("original"));
    assert!(!serialized.contains("refreshed"));
    assert!(serialized.contains("[REDACTED]"));
}

proptest! {
    #[test]
    fn generated_output_overlap_repetition_and_scalars(part in "[qxyz]{2,8}") {
        let token = format!("q{part}q");
        let overlap = &token[1..];
        let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
        redactor.register_exact_secret(&token);
        redactor.register_exact_secret(overlap);
        let input = json!({"value": format!("prefix:{token}{token}{overlap}:suffix")});
        let output = scrub_response_value(&redactor, &input).expect("safe response").to_string();
        prop_assert!(!output.contains(&token));
        prop_assert!(!output.contains(overlap));
        for scalar in ["null", "0", "1"] {
            let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
            redactor.register_exact_secret(scalar);
            let input = json!({"value": format!("prefix:{scalar}{scalar}:suffix")});
            let output = scrub_response_value(&redactor, &input).expect("safe scalar string").to_string();
            prop_assert!(!output.contains(scalar));
        }
        let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
        redactor.register_exact_secret("REDACTED");
        let failure = scrub_response_value(&redactor, &json!({"value":"REDACTED"}));
        prop_assert!(failure.is_err());
    }
    #[test]
    fn repeated_and_adjacent_secrets_are_removed(secret in "[a-z]{4,12}") {
        let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
        redactor.register_exact_secret(&secret);
        let value = json!({"result": format!("prefix {secret}{secret} {secret} suffix")});
        let clean = scrub_response_value(&redactor, &value).unwrap();
        prop_assert!(!clean.to_string().contains(&secret));
        prop_assert!(clean.to_string().contains("[REDACTED]"));
    }
}

#[tokio::test]
async fn provider_body_and_pagination_header_are_scrubbed_before_return() {
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::method};
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("x-next-page-token", "prefix-synthetic-secret-suffix")
                .set_body_json(json!({"data": ["synthetic-secret"]})),
        )
        .mount(&server)
        .await;
    let base = url::Url::parse(&format!("{}/api/v4", server.uri())).unwrap();
    let executor =
        HttpExecutor::new(base, Secret::new("synthetic-secret".into()), Tier::Reader).unwrap();
    let value = executor
        .execute_async("contacts.list", json!({}))
        .await
        .unwrap();
    let text = value.to_string();
    assert!(!text.contains("synthetic-secret"));
    assert!(text.contains("[REDACTED]"));
}
