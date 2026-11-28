use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_google_auth::{Rs256Error, Rs256Signer, ServiceAccountClaims};
use ring::signature::{RSA_PKCS1_2048_8192_SHA256, UnparsedPublicKey};

const PKCS8: &str = include_str!("fixtures/rs256-test-pkcs8.pem");
const PKCS1: &str = include_str!("fixtures/rs256-test-pkcs1.pem");
const PUBLIC: &[u8] = include_bytes!("fixtures/rs256-test-public.der");

fn claims() -> ServiceAccountClaims {
    ServiceAccountClaims {
        iss: "service@example.invalid".into(),
        scope: "scope".into(),
        aud: "https://example.invalid/token".into(),
        iat: 100,
        exp: 3700,
        sub: None,
    }
}

#[test]
fn both_pem_formats_sign_verifiable_jwts() {
    for pem in [PKCS8, PKCS1] {
        let signer = Rs256Signer::from_pem(pem).expect("valid test key");
        let jwt = signer
            .sign_jwt(Some("test-key"), &claims())
            .expect("sign JWT");
        let parts: Vec<_> = jwt.expose_secret().split('.').collect();
        assert_eq!(parts.len(), 3);
        let header: serde_json::Value =
            serde_json::from_slice(&URL_SAFE_NO_PAD.decode(parts[0]).expect("header encoding"))
                .expect("header JSON");
        assert_eq!(header["kid"], "test-key");
        assert_eq!(header["alg"], "RS256");
        let signature = URL_SAFE_NO_PAD
            .decode(parts[2])
            .expect("signature encoding");
        UnparsedPublicKey::new(&RSA_PKCS1_2048_8192_SHA256, PUBLIC)
            .verify(format!("{}.{}", parts[0], parts[1]).as_bytes(), &signature)
            .expect("valid RSA signature");
    }
}

#[test]
fn invalid_claims_and_pem_are_rejected() {
    let signer = Rs256Signer::from_pem(PKCS8).expect("valid test key");
    let mut bad = claims();
    bad.exp += 1;
    assert!(matches!(
        signer.sign_jwt(None, &bad),
        Err(Rs256Error::InvalidClaims)
    ));
    bad.iat = i64::MAX;
    assert!(matches!(
        signer.sign_jwt(None, &bad),
        Err(Rs256Error::InvalidClaims)
    ));
    for pem in [
        "",
        "-----BEGIN PRIVATE KEY-----\n!\n-----END PRIVATE KEY-----",
        "-----BEGIN ENCRYPTED PRIVATE KEY-----\nAAAA\n-----END ENCRYPTED PRIVATE KEY-----",
    ] {
        assert!(matches!(
            Rs256Signer::from_pem(pem),
            Err(Rs256Error::InvalidKey)
        ));
    }
}

#[test]
fn jwt_claims_and_direct_signatures_match_across_key_formats() {
    let first = Rs256Signer::from_pem(PKCS8).expect("PKCS#8 key");
    let second = Rs256Signer::from_pem(PKCS1).expect("PKCS#1 key");
    let message = b"direct signing test";
    let signature = first.sign_bytes(message).expect("sign bytes");
    assert_eq!(signature, second.sign_bytes(message).expect("sign bytes"));
    UnparsedPublicKey::new(&RSA_PKCS1_2048_8192_SHA256, PUBLIC)
        .verify(message, &signature)
        .expect("valid direct signature");

    let mut subject_claims = claims();
    subject_claims.sub = Some("user@example.invalid".into());
    let jwt = first.sign_jwt(None, &subject_claims).expect("sign JWT");
    let parts: Vec<_> = jwt.expose_secret().split('.').collect();
    let header: serde_json::Value =
        serde_json::from_slice(&URL_SAFE_NO_PAD.decode(parts[0]).expect("header encoding"))
            .expect("header JSON");
    assert_eq!(header["typ"], "JWT");
    assert!(header.get("kid").is_none());
    let payload: serde_json::Value =
        serde_json::from_slice(&URL_SAFE_NO_PAD.decode(parts[1]).expect("payload encoding"))
            .expect("payload JSON");
    assert_eq!(payload["iss"], subject_claims.iss);
    assert_eq!(payload["scope"], subject_claims.scope);
    assert_eq!(payload["aud"], subject_claims.aud);
    assert_eq!(payload["iat"], subject_claims.iat);
    assert_eq!(payload["exp"], subject_claims.exp);
    assert_eq!(payload["sub"], "user@example.invalid");

    subject_claims.iat = -1;
    subject_claims.exp = 3599;
    assert!(matches!(
        first.sign_jwt(None, &subject_claims),
        Err(Rs256Error::InvalidClaims)
    ));
    let duplicate_footer = format!("{}\n-----END PRIVATE KEY-----", PKCS8.trim_end());
    assert!(matches!(
        Rs256Signer::from_pem(&duplicate_footer),
        Err(Rs256Error::InvalidKey)
    ));
}
