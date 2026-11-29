//! Verification of Svix-compatible Resend webhook signatures.
use base64::{Engine as _, engine::general_purpose::STANDARD};
use ring::hmac;
use subtle::ConstantTimeEq;

/// Verify one or more space-separated `v1,<base64>` signatures.
#[must_use]
pub fn verify(
    secret: &str,
    id: &str,
    timestamp: &str,
    body: &[u8],
    signatures: &str,
    now: i64,
) -> bool {
    let Ok(seconds) = timestamp.parse::<i64>() else {
        return false;
    };
    if now.abs_diff(seconds) > 300 {
        return false;
    }
    let Some(encoded) = secret.strip_prefix("whsec_") else {
        return false;
    };
    let Ok(key_bytes) = STANDARD.decode(encoded) else {
        return false;
    };
    let key = hmac::Key::new(hmac::HMAC_SHA256, &key_bytes);
    let mut context = hmac::Context::with_key(&key);
    context.update(id.as_bytes());
    context.update(b".");
    context.update(timestamp.as_bytes());
    context.update(b".");
    context.update(body);
    let expected = context.sign();
    signatures
        .split_whitespace()
        .filter_map(|s| s.strip_prefix("v1,"))
        .filter_map(|s| STANDARD.decode(s).ok())
        .any(|candidate| {
            candidate.len() == expected.as_ref().len()
                && bool::from(candidate.as_slice().ct_eq(expected.as_ref()))
        })
}

/// Verify either Svix or Resend webhook header names against the exact body.
#[must_use]
pub fn verify_headers(secret: &str, headers: &http::HeaderMap, body: &[u8], now: i64) -> bool {
    for prefix in ["svix", "webhook"] {
        let get = |suffix: &str| {
            headers
                .get(format!("{prefix}-{suffix}"))
                .and_then(|value| value.to_str().ok())
        };
        if let (Some(id), Some(timestamp), Some(signature)) =
            (get("id"), get("timestamp"), get("signature"))
            && verify(secret, id, timestamp, body, signature, now)
        {
            return true;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn accepts_a_matching_signature_and_rejects_stale_or_invalid() {
        let key = b"example signing key";
        let secret = format!("whsec_{}", STANDARD.encode(key));
        let mac = hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, key), b"msg.1000.hello");
        let signatures = format!("v1,YmFk v1,{}", STANDARD.encode(mac.as_ref()));
        assert!(verify(&secret, "msg", "1000", b"hello", &signatures, 1300));
        assert!(!verify(&secret, "msg", "1000", b"hello", &signatures, 1301));
        assert!(!verify(
            &secret,
            "msg",
            "1000",
            b"changed",
            &signatures,
            1000
        ));
    }
}
