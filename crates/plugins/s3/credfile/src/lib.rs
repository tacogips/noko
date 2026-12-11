#![forbid(unsafe_code)]

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;
use base64::{Engine, engine::general_purpose::STANDARD};
use noko_plugin_s3_core::PrincipalId;
pub use noko_plugin_s3_core::{
    InboundCredential, PaginationKeyRing, SecretBytes, UpstreamCredentials,
};
use serde::Deserialize;
use std::{collections::BTreeMap, path::Path};
use zeroize::Zeroizing;

#[derive(Debug, thiserror::Error)]
pub enum CredentialError {
    #[error("credential file is inaccessible or insecure")]
    File,
    #[error("invalid credential file")]
    Invalid,
}
#[derive(Debug, Clone, Default)]
pub struct InboundCredentialStore {
    records: BTreeMap<String, InboundCredential>,
}
impl InboundCredentialStore {
    pub fn get(&self, access_key_id: &str) -> Option<&InboundCredential> {
        self.records.get(access_key_id)
    }
    pub fn len(&self) -> usize {
        self.records.len()
    }
    pub fn is_empty(&self) -> bool {
        self.records.is_empty()
    }
}
struct SecretString(Zeroizing<String>);
impl<'de> Deserialize<'de> for SecretString {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        String::deserialize(deserializer).map(|value| Self(Zeroizing::new(value)))
    }
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Entry {
    access_key_id: String,
    secret_access_key: SecretString,
    principal_id: Option<String>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct InboundFile {
    version: u32,
    records: Vec<Entry>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct UpstreamFile {
    version: u32,
    active: Entry,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct PaginationFile {
    version: u32,
    active_key_id: String,
    keys: BTreeMap<String, SecretString>,
}
fn read(path: &Path) -> Result<Zeroizing<Vec<u8>>, CredentialError> {
    noko_fsafe::read_private(
        path,
        1024 * 1024,
        &noko_fsafe::OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(0o600),
        },
    )
    .map(Zeroizing::new)
    .map_err(|_| CredentialError::File)
}
fn valid_entry(entry: &Entry) -> bool {
    !entry.access_key_id.is_empty() && entry.secret_access_key.0.len() >= 16
}
pub fn load_inbound_file(path: &Path) -> Result<InboundCredentialStore, CredentialError> {
    let bytes = read(path)?;
    let file: InboundFile = serde_json::from_slice(&bytes).map_err(|_| CredentialError::Invalid)?;
    if file.version != 1 {
        return Err(CredentialError::Invalid);
    }
    let mut records = BTreeMap::new();
    for entry in file.records {
        if !valid_entry(&entry) {
            return Err(CredentialError::Invalid);
        }
        let principal_id = PrincipalId::parse(
            entry
                .principal_id
                .as_deref()
                .ok_or(CredentialError::Invalid)?,
        )
        .map_err(|_| CredentialError::Invalid)?;
        let credential = InboundCredential {
            access_key_id: entry.access_key_id.clone(),
            secret_access_key: SecretBytes::new(entry.secret_access_key.0.as_bytes().to_vec()),
            principal_id,
        };
        if records.insert(entry.access_key_id, credential).is_some() {
            return Err(CredentialError::Invalid);
        }
    }
    Ok(InboundCredentialStore { records })
}
pub fn load_upstream_file(path: &Path) -> Result<UpstreamCredentials, CredentialError> {
    let bytes = read(path)?;
    let file: UpstreamFile =
        serde_json::from_slice(&bytes).map_err(|_| CredentialError::Invalid)?;
    if file.version != 1 || !valid_entry(&file.active) || file.active.principal_id.is_some() {
        return Err(CredentialError::Invalid);
    }
    Ok(UpstreamCredentials {
        access_key_id: file.active.access_key_id,
        secret_access_key: SecretBytes::new(file.active.secret_access_key.0.as_bytes().to_vec()),
    })
}
pub fn load_pagination_file(path: &Path) -> Result<PaginationKeyRing, CredentialError> {
    let bytes = read(path)?;
    let file: PaginationFile =
        serde_json::from_slice(&bytes).map_err(|_| CredentialError::Invalid)?;
    if file.version != 1
        || file.active_key_id.is_empty()
        || !file.keys.contains_key(&file.active_key_id)
    {
        return Err(CredentialError::Invalid);
    }
    let mut keys = BTreeMap::new();
    for (id, value) in file.keys {
        let value = &value.0;
        if id.is_empty() {
            return Err(CredentialError::Invalid);
        }
        let mut decoded = Zeroizing::new([0u8; 48]);
        let length = if value.len() == 64 && value.bytes().all(|c| c.is_ascii_hexdigit()) {
            for (i, byte) in decoded[..32].iter_mut().enumerate() {
                *byte = u8::from_str_radix(&value[i * 2..i * 2 + 2], 16)
                    .map_err(|_| CredentialError::Invalid)?;
            }
            32
        } else {
            STANDARD
                .decode_slice(value.as_bytes(), decoded.as_mut())
                .map_err(|_| CredentialError::Invalid)?
        };
        if length != 32 {
            return Err(CredentialError::Invalid);
        }
        let mut key = Zeroizing::new([0u8; 32]);
        key.copy_from_slice(&decoded[..32]);
        keys.insert(id, key);
    }
    Ok(PaginationKeyRing {
        active_key_id: file.active_key_id,
        keys,
    })
}
