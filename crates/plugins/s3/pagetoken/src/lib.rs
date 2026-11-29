#![forbid(unsafe_code)]

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_plugin_s3_core::PaginationKeyRing;
use ring::{
    aead,
    rand::{SecureRandom, SystemRandom},
};
use serde::{Deserialize, Serialize};

const MAX_TOKEN_BYTES: usize = 16 * 1024;
const TTL_SECONDS: u64 = 900;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PageTokenScope {
    pub backend: String,
    pub principal: String,
    pub operation: String,
    pub bucket: String,
    pub grant_prefix: String,
    pub requested_prefix: String,
    pub delimiter: String,
}

#[derive(Debug, thiserror::Error)]
#[error("invalid pagination token")]
pub struct PageTokenError;

#[derive(Serialize, Deserialize)]
struct Payload {
    scope: PageTokenScope,
    expires_at: u64,
    cursor: String,
}

pub struct PageTokenCodec {
    keys: PaginationKeyRing,
}

impl PageTokenCodec {
    pub fn new(keys: PaginationKeyRing) -> Result<Self, PageTokenError> {
        if keys.active_key_id.is_empty() || !keys.keys.contains_key(&keys.active_key_id) {
            return Err(PageTokenError);
        }
        Ok(Self { keys })
    }

    pub fn encode(
        &self,
        scope: &PageTokenScope,
        cursor: &str,
        now: u64,
    ) -> Result<String, PageTokenError> {
        let expires_at = now.checked_add(TTL_SECONDS).ok_or(PageTokenError)?;
        let payload = Payload {
            scope: scope.clone(),
            expires_at,
            cursor: cursor.to_owned(),
        };
        let mut data = serde_json::to_vec(&payload).map_err(|_| PageTokenError)?;
        let mut nonce = [0u8; 12];
        SystemRandom::new()
            .fill(&mut nonce)
            .map_err(|_| PageTokenError)?;
        let key_id = &self.keys.active_key_id;
        let key = self.keys.keys.get(key_id).ok_or(PageTokenError)?;
        let key = aead::LessSafeKey::new(
            aead::UnboundKey::new(&aead::AES_256_GCM, key.as_ref()).map_err(|_| PageTokenError)?,
        );
        key.seal_in_place_append_tag(
            aead::Nonce::assume_unique_for_key(nonce),
            aead::Aad::from(key_id.as_bytes()),
            &mut data,
        )
        .map_err(|_| PageTokenError)?;
        let mut encrypted = nonce.to_vec();
        encrypted.extend_from_slice(&data);
        let token = format!(
            "{}.{}",
            URL_SAFE_NO_PAD.encode(key_id),
            URL_SAFE_NO_PAD.encode(encrypted)
        );
        if token.len() > MAX_TOKEN_BYTES {
            return Err(PageTokenError);
        }
        Ok(token)
    }

    pub fn decode(
        &self,
        token: &str,
        expected: &PageTokenScope,
        now: u64,
    ) -> Result<String, PageTokenError> {
        if token.len() > MAX_TOKEN_BYTES {
            return Err(PageTokenError);
        }
        let (encoded_id, encoded_data) = token.split_once('.').ok_or(PageTokenError)?;
        let id_bytes = decode_canonical(encoded_id)?;
        let key_id = std::str::from_utf8(&id_bytes).map_err(|_| PageTokenError)?;
        let key = self.keys.keys.get(key_id).ok_or(PageTokenError)?;
        let mut data = decode_canonical(encoded_data)?;
        if data.len() < 12 + 16 {
            return Err(PageTokenError);
        }
        let nonce: [u8; 12] = data[..12].try_into().map_err(|_| PageTokenError)?;
        let key = aead::LessSafeKey::new(
            aead::UnboundKey::new(&aead::AES_256_GCM, key.as_ref()).map_err(|_| PageTokenError)?,
        );
        let plaintext = key
            .open_in_place(
                aead::Nonce::assume_unique_for_key(nonce),
                aead::Aad::from(key_id.as_bytes()),
                &mut data[12..],
            )
            .map_err(|_| PageTokenError)?;
        let payload: Payload = serde_json::from_slice(plaintext).map_err(|_| PageTokenError)?;
        if &payload.scope != expected || now > payload.expires_at {
            return Err(PageTokenError);
        }
        Ok(payload.cursor)
    }
}

fn decode_canonical(value: &str) -> Result<Vec<u8>, PageTokenError> {
    let decoded = URL_SAFE_NO_PAD.decode(value).map_err(|_| PageTokenError)?;
    if URL_SAFE_NO_PAD.encode(&decoded) != value {
        return Err(PageTokenError);
    }
    Ok(decoded)
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    use std::collections::BTreeMap;
    use zeroize::Zeroizing;

    fn codec() -> PageTokenCodec {
        PageTokenCodec::new(PaginationKeyRing {
            active_key_id: "one".into(),
            keys: BTreeMap::from([("one".into(), Zeroizing::new([7; 32]))]),
        })
        .unwrap()
    }
    fn scope() -> PageTokenScope {
        PageTokenScope {
            backend: "b".into(),
            principal: "p".into(),
            operation: "list".into(),
            bucket: "bucket".into(),
            grant_prefix: "a".into(),
            requested_prefix: "ab".into(),
            delimiter: "/".into(),
        }
    }
    #[test]
    fn rejects_scope_expiry_and_wire_tampering() {
        let codec = codec();
        let s = scope();
        let token = codec.encode(&s, "cursor", 10).unwrap();
        assert_eq!(codec.decode(&token, &s, 910).unwrap(), "cursor");
        assert!(codec.decode(&token, &s, 911).is_err());
        for field in 0..7 {
            let mut changed = s.clone();
            match field {
                0 => &mut changed.backend,
                1 => &mut changed.principal,
                2 => &mut changed.operation,
                3 => &mut changed.bucket,
                4 => &mut changed.grant_prefix,
                5 => &mut changed.requested_prefix,
                _ => &mut changed.delimiter,
            }
            .push('x');
            assert!(codec.decode(&token, &changed, 10).is_err());
        }
        assert!(codec.decode(&(token.clone() + "="), &s, 10).is_err());
        assert!(codec.decode(&"x".repeat(16385), &s, 10).is_err());
        let (id, body) = token.split_once('.').unwrap();
        assert!(codec.decode(&format!("eA.{body}"), &s, 10).is_err());
        let mut bytes = URL_SAFE_NO_PAD.decode(body).unwrap();
        bytes[12] ^= 1;
        assert!(
            codec
                .decode(&format!("{id}.{}", URL_SAFE_NO_PAD.encode(bytes)), &s, 10)
                .is_err()
        );
    }
    proptest! {
        #[test]
        fn roundtrip_cursor(cursor in ".{0,128}", now in 0u64..1_000_000) {
            let codec = codec();
            let s = scope();
            let token = codec.encode(&s, &cursor, now).unwrap();
            prop_assert_eq!(codec.decode(&token, &s, now).unwrap(), cursor);
        }
    }
}
