use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_oauth::*;
use proptest::prelude::*;
use rand_core::TryRngCore;

struct Fixed(Vec<u8>);
impl TryRngCore for Fixed {
    type Error = std::io::Error;
    fn try_next_u32(&mut self) -> Result<u32, Self::Error> {
        Err(std::io::Error::other("unused"))
    }
    fn try_next_u64(&mut self) -> Result<u64, Self::Error> {
        Err(std::io::Error::other("unused"))
    }
    fn try_fill_bytes(&mut self, dst: &mut [u8]) -> Result<(), Self::Error> {
        if self.0.len() != dst.len() {
            return Err(std::io::Error::other("entropy failed"));
        }
        dst.copy_from_slice(&self.0);
        Ok(())
    }
}
#[test]
fn secret_and_pkce_vector() {
    let secret = SecretString::new("secret value");
    assert_eq!(format!("{secret:?} {secret}"), "[REDACTED] [REDACTED]");
    let raw = URL_SAFE_NO_PAD
        .decode("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        .unwrap();
    let (verifier, challenge) = generate_pkce(&mut Fixed(raw), 32).unwrap();
    assert_eq!(
        verifier.0.expose_secret(),
        "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    );
    assert_eq!(challenge.0, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM");
    assert!(matches!(
        generate_pkce(&mut Fixed(vec![]), 32),
        Err(OAuthError::Entropy(_))
    ));
    assert!(matches!(
        generate_state(&mut Fixed(vec![])),
        Err(OAuthError::Entropy(_))
    ));
    assert!(matches!(
        generate_pkce_os(31),
        Err(OAuthError::InvalidInput(_))
    ));
    assert_eq!(generate_pkce_os(48).unwrap().0.0.len(), 64);
}
#[test]
fn codec_examples() {
    assert_eq!(percent_encode_rfc3986("a b+"), "a%20b%2B");
    assert_eq!(
        parse_query("/?x=1&x=2&flag&plus=+").unwrap(),
        vec![
            QueryItem {
                key: "x".into(),
                value: Some("1".into())
            },
            QueryItem {
                key: "x".into(),
                value: Some("2".into())
            },
            QueryItem {
                key: "flag".into(),
                value: None
            },
            QueryItem {
                key: "plus".into(),
                value: Some("+".into())
            }
        ]
    );
    for value in ["/?a=%", "/?a=%2", "/?a=%ZZ", "http://x/", "x"] {
        assert!(parse_query(value).is_err());
    }
    assert!(!build_refresh_token_grant("refresh", "client", "").contains("client_secret"));
}
proptest! {
    #[test]
    fn percent_roundtrip(value in ".*") {
        let encoded = percent_encode_rfc3986(&value);
        let result = parse_query(&format!("/?k={encoded}")).unwrap();
        prop_assert_eq!(result[0].value.as_deref(), Some(value.as_str()));
        prop_assert!(!encoded.contains('+'));
    }
    #[test]
    fn form_roundtrip(items in prop::collection::vec((".*", ".*"), 0..20)) {
        let mut sorted = items.clone(); sorted.sort();
        let encoded = encode_form(&items);
        let result = parse_query(&format!("/?{encoded}")).unwrap();
        let decoded: Vec<_> = result.into_iter().map(|x| (x.key, x.value.unwrap())).collect();
        prop_assert_eq!(decoded, sorted);
    }
    #[test]
    fn pkce_properties(raw in prop::collection::vec(any::<u8>(), 32..49).prop_filter("allowed size", |v| v.len() == 32 || v.len() == 48)) {
        let (verifier, challenge) = generate_pkce(&mut Fixed(raw.clone()), raw.len()).unwrap();
        prop_assert_eq!(verifier.0.expose_secret(), URL_SAFE_NO_PAD.encode(raw));
        prop_assert_eq!(challenge.0, URL_SAFE_NO_PAD.encode(ring::digest::digest(&ring::digest::SHA256, verifier.0.expose_secret().as_bytes())));
    }
}

struct EchoError {
    prefix: usize,
}
impl HttpTransport for EchoError {
    fn post_form<'a>(
        &'a self,
        request: TokenRequest,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>,
    > {
        Box::pin(async move {
            Err(OAuthError::Transport(format!(
                "{}{}",
                "x".repeat(self.prefix),
                request.form[0].1
            )))
        })
    }
}
proptest! {
    #[test]
    fn malformed_percent_never_decodes(suffix in "[g-zG-Z][0-9a-zA-Z]?") {
        let target = format!("/?x=%{}", suffix);
        prop_assert!(parse_query(&target).is_err());
    }
    #[test]
    fn redaction_boundary(secret in "Z[0-9]{3,19}", prefix in 480usize..510) {
        let runtime = tokio::runtime::Builder::new_current_thread().build().unwrap();
        let request = TokenRequest { url: "http://example.test".into(), form: vec![("code".into(), secret.clone())], accept_json: false };
        let err = runtime.block_on(post_form(&EchoError { prefix }, request, tokio_util::sync::CancellationToken::new())).unwrap_err().to_string();
        prop_assert!(!err.contains(&secret));
        if prefix < 500 { prop_assert!(!err.contains(&secret[..1])); }
    }
}
proptest! {
    #[test]
    fn ordered_query_items_roundtrip(items in prop::collection::vec((".+", prop::option::of(".*")), 0..20)) {
        let encoded = items.iter().map(|(key, value)| match value { Some(value) => format!("{}={}", percent_encode_rfc3986(key), percent_encode_rfc3986(value)), None => percent_encode_rfc3986(key) }).collect::<Vec<_>>().join("&");
        let parsed = parse_query(&format!("/?{}", encoded)).unwrap();
        let decoded: Vec<_> = parsed.into_iter().map(|item| (item.key, item.value)).collect();
        prop_assert_eq!(decoded, items);
    }
}
