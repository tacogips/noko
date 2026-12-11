#![forbid(unsafe_code)]

pub mod subscription;

use ring::hmac;
use serde_json::{Map, Value};
use subtle::ConstantTimeEq;

/// Maximum accepted webhook body size.
pub const MAX_BODY_SIZE: usize = 1024 * 1024;

/// A decoded story insights payload, including fields added by the provider.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub struct StoryInsights {
    pub additional_fields: Map<String, Value>,
}

/// Known and unknown Instagram change types.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub enum InstagramWebhookField {
    StoryInsights(StoryInsights),
    Unknown { field: String, value: Value },
}

/// A change retains any unrecognized metadata from the original payload.
#[derive(Debug, Clone, PartialEq)]
pub struct Change {
    pub field: InstagramWebhookField,
    pub additional_fields: Map<String, Value>,
}

impl serde::Serialize for Change {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeStruct;
        let mut output = serializer.serialize_struct("Change", 3)?;
        match &self.field {
            InstagramWebhookField::StoryInsights(value) => {
                output.serialize_field("field", "story_insights")?;
                output.serialize_field("value", &value.additional_fields)?;
            }
            InstagramWebhookField::Unknown { field, value } => {
                output.serialize_field("field", field)?;
                output.serialize_field("value", value)?;
            }
        }
        output.serialize_field("additional_fields", &self.additional_fields)?;
        output.end()
    }
}

/// Verify a webhook signature before parsing the body.
pub fn verify_signature(secret: &[u8], body: &[u8], signature: &str) -> bool {
    if body.len() > MAX_BODY_SIZE {
        return false;
    }
    let Some(hex) = signature.strip_prefix("sha256=") else {
        return false;
    };
    if hex.len() != 64 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return false;
    }
    let mut provided = [0_u8; 32];
    for (i, pair) in hex.as_bytes().as_chunks::<2>().0.iter().enumerate() {
        let Ok(text) = std::str::from_utf8(pair) else {
            return false;
        };
        let Ok(byte) = u8::from_str_radix(text, 16) else {
            return false;
        };
        provided[i] = byte;
    }
    let key = hmac::Key::new(hmac::HMAC_SHA256, secret);
    let expected = hmac::sign(&key, body);
    bool::from(expected.as_ref().ct_eq(&provided))
}

/// Check the provider challenge token without data-dependent byte comparison.
pub fn verify_challenge(expected: &str, supplied: &str) -> bool {
    bool::from(expected.as_bytes().ct_eq(supplied.as_bytes()))
}

/// Verify a challenge request and return the original challenge only on success.
pub fn challenge_response<'a>(
    mode: &str,
    expected: &str,
    supplied: &str,
    challenge: &'a str,
) -> Result<&'a str, &'static str> {
    if mode != "subscribe" || expected.is_empty() || !verify_challenge(expected, supplied) {
        return Err("CHALLENGE_REJECTED");
    }
    Ok(challenge)
}

/// Authenticate the exact raw request bytes before decoding any event.
pub fn verify_and_decode(
    secret: &[u8],
    body: &[u8],
    signature: &str,
) -> Result<Vec<Change>, String> {
    if secret.is_empty() || !verify_signature(secret, body, signature) {
        return Err("INVALID_SIGNATURE".into());
    }
    decode(body)
}

/// Decode a flat change or an object containing a `changes` array.
pub fn decode(body: &[u8]) -> Result<Vec<Change>, String> {
    if body.len() > MAX_BODY_SIZE {
        return Err("webhook body too large".into());
    }
    let value: Value = serde_json::from_slice(body).map_err(|_| "invalid webhook JSON")?;
    let object = value.as_object().ok_or("expected webhook object")?;
    let values = match object.get("changes") {
        Some(Value::Array(changes)) => changes.clone(),
        Some(_) => return Err("changes must be an array".into()),
        None => vec![value],
    };
    values
        .into_iter()
        .map(|value| {
            let mut object = value.as_object().cloned().ok_or("expected change object")?;
            let field = object
                .remove("field")
                .and_then(|value| value.as_str().map(str::to_owned))
                .ok_or("missing field")?;
            let value = object.remove("value").ok_or("missing value")?;
            let field = if field == "story_insights" {
                InstagramWebhookField::StoryInsights(StoryInsights {
                    additional_fields: value
                        .as_object()
                        .cloned()
                        .ok_or("invalid story insights")?,
                })
            } else {
                InstagramWebhookField::Unknown { field, value }
            };
            Ok(Change {
                field,
                additional_fields: object,
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn signature_and_story_insights() {
        let body = br#"{"changes":[{"field":"story_insights","value":{"reach":7},"extra":true}]}"#;
        let digest = hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, b"secret"), body);
        let signature = format!(
            "sha256={}",
            digest
                .as_ref()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>()
        );
        assert!(verify_signature(b"secret", body, &signature));
        assert!(!verify_signature(b"wrong", body, &signature));
        let changes = decode(body).expect("valid payload");
        assert_eq!(
            serde_json::to_value(&changes[0]).unwrap(),
            serde_json::json!({"field":"story_insights", "value":{"reach":7}, "additional_fields":{"extra":true}})
        );
        assert!(matches!(
            changes[0].field,
            InstagramWebhookField::StoryInsights(_)
        ));
        assert_eq!(
            changes[0].additional_fields.get("extra"),
            Some(&Value::Bool(true))
        );
        let oversized = format!(r#"{{"changes":[],"pad":"{}"}}"#, "x".repeat(MAX_BODY_SIZE));
        assert!(serde_json::from_str::<Value>(&oversized).is_ok());
        let digest = hmac::sign(
            &hmac::Key::new(hmac::HMAC_SHA256, b"secret"),
            oversized.as_bytes(),
        );
        let oversized_signature = format!(
            "sha256={}",
            digest
                .as_ref()
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>()
        );
        assert!(!verify_signature(
            b"secret",
            oversized.as_bytes(),
            &oversized_signature
        ));
        assert!(decode(oversized.as_bytes()).is_err());
        assert!(verify_and_decode(b"secret", oversized.as_bytes(), &oversized_signature).is_err());
    }
}

#[cfg(test)]
mod challenge_tests {
    use super::*;

    #[test]
    fn challenge_requires_matching_nonempty_secret_and_subscribe_mode() {
        assert_eq!(
            challenge_response("subscribe", "secret", "secret", "42"),
            Ok("42")
        );
        assert!(challenge_response("unsubscribe", "secret", "secret", "42").is_err());
        assert!(challenge_response("subscribe", "secret", "wrong", "42").is_err());
        assert!(challenge_response("subscribe", "", "", "42").is_err());
    }

    #[test]
    fn authentication_precedes_flat_decoding() {
        let body = br#"{"field":"story_insights","value":{"reach":7},"extra":true}"#;
        let signature = hmac::sign(&hmac::Key::new(hmac::HMAC_SHA256, b"secret"), body)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>();
        let parsed =
            verify_and_decode(b"secret", body, &format!("sha256={signature}")).expect("valid");
        assert!(matches!(
            parsed[0].field,
            InstagramWebhookField::StoryInsights(_)
        ));
        assert_eq!(
            parsed[0].additional_fields.get("extra"),
            Some(&Value::Bool(true))
        );
        assert!(verify_and_decode(b"secret", body, "sha256=00").is_err());
        assert!(verify_and_decode(b"", body, &format!("sha256={signature}")).is_err());
    }
}
