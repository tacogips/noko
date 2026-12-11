#![forbid(unsafe_code)]

use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, fmt, future::Future, pin::Pin};
use zeroize::Zeroizing;

macro_rules! enums {
    ($($name:ident { $($variant:ident),+ $(,)? })+) => {$ (
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
        #[serde(rename_all = "camelCase")]
        pub enum $name { $($variant),+ }
    )+};
}
enums! {
    BackendKind { Posix, S3, Samba }
    AddressingStyle { Path, VirtualHost }
    Operation { ListBuckets, HeadBucket, ListObjectsV2, HeadObject, GetObject, PutObject, DeleteObject }
    Capability { ConditionalReads, ConditionalWrites, RangeReads, ChecksumSha256, ChecksumCrc32c, PaginationTokens, DurabilityModes }
    ChecksumAlgorithm { Sha256, Crc32c }
    LayoutPolicy { ManagedPrivateLayout, SharedLocalDirectory }
    DurabilityMode { Relaxed, Data, Strict }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum BackendError {
    #[error("invalid argument")]
    InvalidArgument,
    #[error("invalid bucket name")]
    InvalidBucketName,
    #[error("invalid object key")]
    InvalidObjectKey,
    #[error("bucket does not exist")]
    NoSuchBucket,
    #[error("object does not exist")]
    NoSuchKey,
    #[error("bucket already exists")]
    BucketAlreadyExists,
    #[error("precondition failed")]
    PreconditionFailed,
    #[error("not modified")]
    NotModified,
    #[error("invalid range")]
    InvalidRange,
    #[error("entity too large")]
    EntityTooLarge,
    #[error("recovery directory depth or count limit exceeded")]
    RecoveryLimitExceeded,
    #[error("checksum mismatch")]
    ChecksumMismatch,
    #[error("access denied")]
    AccessDenied,
    #[error("backend unavailable")]
    Unavailable,
    #[error("operation unsupported by the filesystem")]
    Unsupported,
    #[error("internal error")]
    Internal,
}
macro_rules! string_type {
    ($name:ident, $check:expr, $err:expr) => {
        #[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
        #[serde(transparent)]
        pub struct $name(String);
        impl $name {
            pub fn parse(value: &str) -> Result<Self, BackendError> {
                if ($check)(value) {
                    Ok(Self(value.to_owned()))
                } else {
                    Err($err)
                }
            }
            pub fn as_str(&self) -> &str {
                &self.0
            }
        }
        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                self.0.fmt(f)
            }
        }
        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
                let value = String::deserialize(d)?;
                Self::parse(&value).map_err(serde::de::Error::custom)
            }
        }
    };
}
string_type!(
    BucketName,
    |s: &str| (3..=63).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        && s.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric)
        && s.as_bytes().last().is_some_and(u8::is_ascii_alphanumeric)
        && s.parse::<std::net::Ipv4Addr>().is_err(),
    BackendError::InvalidBucketName
);
string_type!(
    ObjectKey,
    |s: &str| s.len() <= 1024 && noko_fsafe::valid_rel(s),
    BackendError::InvalidObjectKey
);
string_type!(
    PrincipalId,
    |s: &str| !s.is_empty() && !s.contains('\0'),
    BackendError::InvalidArgument
);
string_type!(
    VersionToken,
    |s: &str| !s.is_empty() && !s.contains('\0'),
    BackendError::InvalidArgument
);
string_type!(
    EntityTag,
    |s: &str| !s.is_empty() && !s.contains('\0'),
    BackendError::InvalidArgument
);

#[derive(Clone, PartialEq, Eq)]
pub struct SecretBytes(pub Zeroizing<Vec<u8>>);
impl SecretBytes {
    pub fn new(bytes: Vec<u8>) -> Self {
        Self(Zeroizing::new(bytes))
    }
    pub fn expose(&self) -> &[u8] {
        &self.0
    }
}
impl fmt::Debug for SecretBytes {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}
impl fmt::Display for SecretBytes {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}
#[derive(Debug, Clone)]
pub struct UpstreamCredentials {
    pub access_key_id: String,
    pub secret_access_key: SecretBytes,
}
#[derive(Debug, Clone)]
pub struct InboundCredential {
    pub access_key_id: String,
    pub secret_access_key: SecretBytes,
    pub principal_id: PrincipalId,
}
#[derive(Clone)]
pub struct PaginationKeyRing {
    pub active_key_id: String,
    pub keys: BTreeMap<String, Zeroizing<[u8; 32]>>,
}
impl fmt::Debug for PaginationKeyRing {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PaginationKeyRing")
            .field("active_key_id", &self.active_key_id)
            .field("keys", &"[REDACTED]")
            .finish()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ObjectMetadata {
    pub key: ObjectKey,
    pub size: u64,
    pub etag: Option<EntityTag>,
    pub version: Option<VersionToken>,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ByteRange {
    pub start: u64,
    pub end_inclusive: u64,
}
#[derive(Debug, Clone, Default)]
pub struct ReadConditions {
    pub if_match: Option<EntityTag>,
    pub if_none_match: Option<EntityTag>,
}
#[derive(Debug, Clone, Default)]
pub struct WriteConditions {
    pub if_match: Option<EntityTag>,
    pub if_none_match: Option<EntityTag>,
}
#[derive(Debug, Clone)]
pub struct ListRequest {
    pub bucket: BucketName,
    pub prefix: String,
    pub delimiter: Option<String>,
    pub continuation_token: Option<String>,
    pub max_keys: usize,
}
#[derive(Debug, Clone, Default)]
pub struct ListPage {
    pub objects: Vec<ObjectMetadata>,
    pub common_prefixes: Vec<String>,
    pub next_token: Option<String>,
}
#[derive(Debug, Clone)]
pub struct GetObjectResult {
    pub metadata: ObjectMetadata,
    pub body: Vec<u8>,
}
#[derive(Debug, Clone)]
pub struct PutObjectRequest {
    pub bucket: BucketName,
    pub key: ObjectKey,
    pub body: Vec<u8>,
    pub conditions: WriteConditions,
}
pub struct ChunkReader {
    chunks: std::vec::IntoIter<Vec<u8>>,
    total: u64,
    max_object_bytes: u64,
    max_chunk_bytes: usize,
}
impl ChunkReader {
    pub fn new(chunks: Vec<Vec<u8>>, max_object_bytes: u64, max_chunk_bytes: usize) -> Self {
        Self {
            chunks: chunks.into_iter(),
            total: 0,
            max_object_bytes,
            max_chunk_bytes,
        }
    }
    pub fn next_chunk(&mut self) -> Result<Option<Vec<u8>>, BackendError> {
        let Some(chunk) = self.chunks.next() else {
            return Ok(None);
        };
        self.total = self
            .total
            .checked_add(chunk.len() as u64)
            .ok_or(BackendError::EntityTooLarge)?;
        if chunk.len() > self.max_chunk_bytes || self.total > self.max_object_bytes {
            return Err(BackendError::EntityTooLarge);
        }
        Ok(Some(chunk))
    }
}
pub type BackendFuture<'a, T> = Pin<Box<dyn Future<Output = Result<T, BackendError>> + Send + 'a>>;
pub trait Backend: Send + Sync {
    fn kind(&self) -> BackendKind;
    fn capabilities(&self) -> Vec<Capability>;
    fn probe_ready(&self) -> BackendFuture<'_, ()>;
    fn head_bucket<'a>(&'a self, bucket: &'a BucketName) -> BackendFuture<'a, ()>;
    fn list_objects_v2<'a>(&'a self, request: &'a ListRequest) -> BackendFuture<'a, ListPage>;
    fn head_object<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
    ) -> BackendFuture<'a, ObjectMetadata>;
    fn get_object<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
        range: Option<ByteRange>,
        conditions: &'a ReadConditions,
    ) -> BackendFuture<'a, GetObjectResult>;
    fn put_object(&self, request: PutObjectRequest) -> BackendFuture<'_, ObjectMetadata>;
    fn delete_object<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
    ) -> BackendFuture<'a, ()>;
    fn close(&self) -> BackendFuture<'_, ()>;
}
pub fn crc32c(data: &[u8]) -> u32 {
    let mut crc = !0u32;
    for byte in data {
        crc ^= u32::from(*byte);
        for _ in 0..8 {
            crc = (crc >> 1) ^ (0x82f63b78 & (0u32.wrapping_sub(crc & 1)));
        }
    }
    !crc
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn crc_vector() {
        assert_eq!(crc32c(b"123456789"), 0xe3069283);
    }
    #[test]
    fn keys_are_contained() {
        for key in ["", "../x", "a/../x", "./x", "/x", "a\0b"] {
            assert!(ObjectKey::parse(key).is_err());
        }
        assert!(ObjectKey::parse("a/b").is_ok());
    }
    #[test]
    fn secrets_are_redacted() {
        let secret = SecretBytes::new(b"sentinel-secret".to_vec());
        assert!(!format!("{secret:?} {secret}").contains("sentinel"));
    }
    proptest::proptest! { #[test] fn traversal_is_rejected(s in "[a-z]{1,20}") { let key = format!("{s}/../escape"); proptest::prop_assert!(ObjectKey::parse(&key).is_err()); } }
}
