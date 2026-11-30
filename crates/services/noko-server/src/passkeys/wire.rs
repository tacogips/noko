//! Finite pre-validation before handing typed browser responses to WebAuthn.

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use ciborium::{Value, de::from_reader_with_recursion_limit};
use serde::{Deserialize, Deserializer};

use super::{PasskeyError, PublicKeyCredential, RegisterPublicKeyCredential};

const MAX_AUTHENTICATOR_BYTES: usize = 64 * 1024;
const MAX_CLIENT_DATA_BYTES: usize = 16 * 1024;
const AUTHENTICATOR_HEADER: usize = 37;
const ATTESTED_ID_OFFSET: usize = 55;
const MAX_CBOR_DEPTH: usize = 16;

pub(super) struct Flags {
    pub(super) counter: u32,
    pub(super) backup_eligible: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClientData {
    origin: String,
    #[serde(default)]
    cross_origin: Option<bool>,
    #[serde(default, rename = "topOrigin", deserialize_with = "reject_top_origin")]
    _top_origin: (),
}

fn reject_top_origin<'de, D: Deserializer<'de>>(_: D) -> Result<(), D::Error> {
    Err(serde::de::Error::custom("unapproved top origin"))
}

fn client(data: &[u8], origin: &str) -> Result<(), PasskeyError> {
    if data.len() > MAX_CLIENT_DATA_BYTES {
        return Err(PasskeyError::InvalidRequest);
    }
    let client: ClientData =
        serde_json::from_slice(data).map_err(|_| PasskeyError::Unauthorized)?;
    if client.origin != origin || client.cross_origin == Some(true) {
        return Err(PasskeyError::Unauthorized);
    }
    Ok(())
}

fn credential_id(id: &str, raw_id: &[u8], kind: &str) -> Result<(), PasskeyError> {
    if kind != "public-key"
        || raw_id.is_empty()
        || raw_id.len() > 1023
        || id != URL_SAFE_NO_PAD.encode(raw_id)
    {
        return Err(PasskeyError::Unauthorized);
    }
    Ok(())
}

pub(super) fn registration(
    response: &RegisterPublicKeyCredential,
    origin: &str,
) -> Result<Flags, PasskeyError> {
    credential_id(&response.id, &response.raw_id, &response.type_)?;
    client(&response.response.client_data_json, origin)?;
    let mut bytes = response.response.attestation_object.as_slice();
    if bytes.len() > MAX_AUTHENTICATOR_BYTES {
        return Err(PasskeyError::InvalidRequest);
    }
    let Value::Map(values) = cbor(&mut bytes)? else {
        return Err(PasskeyError::InvalidRequest);
    };
    if !bytes.is_empty() {
        return Err(PasskeyError::InvalidRequest);
    }
    let mut auth_data = values
        .into_iter()
        .filter(|(key, _)| key.as_text() == Some("authData"));
    let Some((_, Value::Bytes(data))) = auth_data.next() else {
        return Err(PasskeyError::InvalidRequest);
    };
    if auth_data.next().is_some() || data.len() < ATTESTED_ID_OFFSET {
        return Err(PasskeyError::InvalidRequest);
    }
    let flags = authenticator_header(&data, true)?;
    let length = usize::from(u16::from_be_bytes([data[53], data[54]]));
    let end = ATTESTED_ID_OFFSET + length;
    if data.get(ATTESTED_ID_OFFSET..end) != Some(response.raw_id.as_slice()) {
        return Err(PasskeyError::Unauthorized);
    }
    let mut tail = &data[end..];
    require_map(&mut tail)?;
    finish_tail(&mut tail, data[32])?;
    Ok(flags)
}

pub(super) fn assertion(
    response: &PublicKeyCredential,
    origin: &str,
) -> Result<Flags, PasskeyError> {
    credential_id(&response.id, &response.raw_id, &response.type_)?;
    client(&response.response.client_data_json, origin)?;
    let data = &response.response.authenticator_data;
    if data.len() > MAX_AUTHENTICATOR_BYTES || response.response.signature.len() > 2048 {
        return Err(PasskeyError::InvalidRequest);
    }
    let flags = authenticator_header(data, false)?;
    finish_tail(&mut &data[AUTHENTICATOR_HEADER..], data[32])?;
    Ok(flags)
}

fn authenticator_header(data: &[u8], attested: bool) -> Result<Flags, PasskeyError> {
    if data.len() < AUTHENTICATOR_HEADER {
        return Err(PasskeyError::InvalidRequest);
    }
    let flags = data[32];
    let backup_eligible = flags & 0x08 != 0;
    if flags & 0x05 != 0x05 || (flags & 0x10 != 0 && !backup_eligible) {
        return Err(PasskeyError::Unauthorized);
    }
    if (flags & 0x40 != 0) != attested {
        return Err(PasskeyError::InvalidRequest);
    }
    Ok(Flags {
        counter: u32::from_be_bytes([data[33], data[34], data[35], data[36]]),
        backup_eligible,
    })
}

fn cbor(data: &mut &[u8]) -> Result<Value, PasskeyError> {
    from_reader_with_recursion_limit(data, MAX_CBOR_DEPTH).map_err(|_| PasskeyError::InvalidRequest)
}

fn require_map(data: &mut &[u8]) -> Result<(), PasskeyError> {
    if !matches!(cbor(data)?, Value::Map(_)) {
        return Err(PasskeyError::InvalidRequest);
    }
    Ok(())
}

fn finish_tail(data: &mut &[u8], flags: u8) -> Result<(), PasskeyError> {
    if flags & 0x80 != 0 {
        require_map(data)?;
    }
    if !data.is_empty() {
        return Err(PasskeyError::InvalidRequest);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nesting_budget_applies_to_otherwise_valid_cbor_values() {
        let nested = |depth| {
            let mut value = Value::Map(Vec::new());
            for _ in 0..depth {
                value = Value::Array(vec![value]);
            }
            let mut encoded = Vec::new();
            ciborium::ser::into_writer(&value, &mut encoded).unwrap();
            encoded
        };
        assert!(cbor(&mut nested(12).as_slice()).is_ok());
        assert!(matches!(
            cbor(&mut nested(20).as_slice()),
            Err(PasskeyError::InvalidRequest)
        ));
    }
}
