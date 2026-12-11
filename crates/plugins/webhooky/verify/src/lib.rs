#![forbid(unsafe_code)]
//! Authenticated inbound deliveries and durable replay prevention.
use noko_sqlitex::{Database, OpenMode, SqliteOptions, TransactionBehavior};
use ring::{digest, hmac};
use std::{fmt::Write, path::Path};
use subtle::ConstantTimeEq;
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SignatureProfile {
    SvixV1,
    TimestampBodyV1,
}
#[derive(Debug, Clone, Copy)]
pub struct SignedMessage<'a> {
    pub delivery_id: Option<&'a str>,
    pub timestamp: u64,
    pub body: &'a [u8],
}
pub struct VerifyInput<'a> {
    pub profile: SignatureProfile,
    pub secret: &'a [u8],
    pub message: SignedMessage<'a>,
    pub signatures: &'a [(&'a str, &'a [u8])],
    pub now: i64,
    pub max_skew_secs: u64,
}
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum VerifyError {
    #[error("invalid message framing")]
    InvalidMessageFraming,
    #[error("timestamp outside allowed skew")]
    TimestampOutOfSkew,
    #[error("invalid signature")]
    InvalidSignature,
    #[error("invalid replay retention")]
    InvalidRetention,
    #[error("replay detected")]
    ReplayDetected,
    #[error("replay store is full")]
    ReplayCacheSaturated,
    #[error("replay store unavailable")]
    ReplayStoreUnavailable,
}
impl VerifyError {
    #[must_use]
    pub fn exit_code(&self) -> i32 {
        match self {
            Self::ReplayStoreUnavailable | Self::ReplayCacheSaturated => 5,
            _ => 4,
        }
    }
}
impl From<noko_sqlitex::SqlitexError> for VerifyError {
    fn from(_: noko_sqlitex::SqlitexError) -> Self {
        Self::ReplayStoreUnavailable
    }
}

/// Canonical encoding is unambiguous for a fixed trusted profile.
pub fn encode_signed_message(
    profile: SignatureProfile,
    message: &SignedMessage<'_>,
) -> Result<Vec<u8>, VerifyError> {
    let prefix = match (profile, message.delivery_id) {
        (SignatureProfile::SvixV1, Some(id))
            if !id.is_empty()
                && id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-') =>
        {
            format!("{id}.{}.", message.timestamp)
        }
        (SignatureProfile::TimestampBodyV1, None) => format!("{}.", message.timestamp),
        _ => return Err(VerifyError::InvalidMessageFraming),
    };
    let mut encoded = prefix.into_bytes();
    encoded.extend_from_slice(message.body);
    Ok(encoded)
}
/// Authenticate before touching replay state.
pub fn verify_signature(input: &VerifyInput<'_>) -> Result<(), VerifyError> {
    let encoded = encode_signed_message(input.profile, &input.message)?;
    let diff = (i128::from(input.now) - i128::from(input.message.timestamp)).unsigned_abs();
    if diff > u128::from(input.max_skew_secs) {
        return Err(VerifyError::TimestampOutOfSkew);
    }
    let key = hmac::Key::new(hmac::HMAC_SHA256, input.secret);
    let expected = hmac::sign(&key, &encoded);
    let valid = input
        .signatures
        .iter()
        .fold(0u8, |acc, (version, signature)| {
            if *version == "v1" && signature.len() == expected.as_ref().len() {
                acc | expected.as_ref().ct_eq(signature).unwrap_u8()
            } else {
                acc
            }
        });
    if valid == 1 {
        Ok(())
    } else {
        Err(VerifyError::InvalidSignature)
    }
}
const SCHEMA_READY: &str = "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = 'replay_expires_at')";
const CREATE_TABLE: &str = "CREATE TABLE IF NOT EXISTS replay (source_id TEXT NOT NULL, replay_id TEXT NOT NULL, expires_at INTEGER NOT NULL, PRIMARY KEY(source_id, replay_id))";
/// Keeps expiry pruning from scanning the whole replay table per delivery.
const CREATE_EXPIRY_INDEX: &str =
    "CREATE INDEX IF NOT EXISTS replay_expires_at ON replay(expires_at)";

/// Verify and atomically record a replay identity in the shared SQLite store.
pub fn verify_and_record(
    input: &VerifyInput<'_>,
    source_id: &str,
    store_path: &Path,
    retention_secs: u64,
    max_capacity: usize,
) -> Result<(), VerifyError> {
    verify_signature(input)?;
    if u128::from(retention_secs) < u128::from(input.max_skew_secs) * 2 {
        return Err(VerifyError::InvalidRetention);
    }
    let expiration = i128::from(input.now) + i128::from(retention_secs);
    let expiration = i64::try_from(expiration).map_err(|_| VerifyError::InvalidRetention)?;
    let encoded = encode_signed_message(input.profile, &input.message)?;
    let replay_id = match input.profile {
        SignatureProfile::SvixV1 => format!(
            "id:{}",
            input
                .message
                .delivery_id
                .ok_or(VerifyError::InvalidMessageFraming)?
        ),
        SignatureProfile::TimestampBodyV1 => {
            let mut hex = String::from("hash:");
            for byte in digest::digest(&digest::SHA256, &encoded).as_ref() {
                let _ = write!(hex, "{byte:02x}");
            }
            hex
        }
    };
    let opts = SqliteOptions {
        require_jsonb: false,
        require_fts5: false,
        ..SqliteOptions::writable_default()
    };
    let parent = store_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(parent).map_err(|_| VerifyError::ReplayStoreUnavailable)?;
    let parent = std::fs::canonicalize(parent).map_err(|_| VerifyError::ReplayStoreUnavailable)?;
    let name = store_path
        .file_name()
        .ok_or(VerifyError::ReplayStoreUnavailable)?;
    let path = parent.join(name);
    let mut db = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &opts,
        CancellationToken::new(),
    )?;
    db.with_transaction(TransactionBehavior::Immediate, |tx| {
        // The index is created last, so its presence proves the schema is complete.
        let ready: bool = tx.query_row(SCHEMA_READY, [], |row| row.get(0))?;
        if !ready {
            tx.execute(CREATE_TABLE, [])?;
            tx.execute(CREATE_EXPIRY_INDEX, [])?;
        }
        tx.execute("DELETE FROM replay WHERE expires_at < ?1", [input.now])?;
        let exists: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM replay WHERE source_id = ?1 AND replay_id = ?2)",
            (source_id, &replay_id),
            |row| row.get(0),
        )?;
        if exists {
            return Err(VerifyError::ReplayDetected);
        }
        let count: i64 = tx.query_row("SELECT COUNT(*) FROM replay", [], |row| row.get(0))?;
        if u128::try_from(count).unwrap_or(u128::MAX) >= max_capacity as u128 {
            return Err(VerifyError::ReplayCacheSaturated);
        }
        tx.execute(
            "INSERT INTO replay (source_id, replay_id, expires_at) VALUES (?1, ?2, ?3)",
            (source_id, &replay_id, expiration),
        )?;
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    fn signed<'a>(
        profile: SignatureProfile,
        msg: SignedMessage<'a>,
        sigs: &'a [(&'a str, &'a [u8])],
    ) -> VerifyInput<'a> {
        VerifyInput {
            profile,
            secret: b"secret",
            message: msg,
            signatures: sigs,
            now: 100,
            max_skew_secs: 10,
        }
    }
    #[test]
    fn check_order_and_no_store_touch() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("replay.sqlite3");
        let mut inp = signed(
            SignatureProfile::SvixV1,
            SignedMessage {
                delivery_id: None,
                timestamp: 0,
                body: b"body",
            },
            &[],
        );
        assert_eq!(
            verify_and_record(&inp, "s", &path, 20, 10),
            Err(VerifyError::InvalidMessageFraming)
        );
        inp.message.delivery_id = Some("id");
        assert_eq!(
            verify_and_record(&inp, "s", &path, 20, 10),
            Err(VerifyError::TimestampOutOfSkew)
        );
        inp.message.timestamp = 100;
        assert_eq!(
            verify_and_record(&inp, "s", &path, 20, 10),
            Err(VerifyError::InvalidSignature)
        );
        assert!(!path.exists());
    }
    #[test]
    fn durable_replay_expiry_saturation_and_retention() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("replay.sqlite3");
        let msg = SignedMessage {
            delivery_id: Some("id"),
            timestamp: 100,
            body: b"body",
        };
        let mac = hmac::sign(
            &hmac::Key::new(hmac::HMAC_SHA256, b"secret"),
            &encode_signed_message(SignatureProfile::SvixV1, &msg).unwrap(),
        );
        let sigs = [("v1", mac.as_ref())];
        let mut inp = signed(SignatureProfile::SvixV1, msg, &sigs);
        assert_eq!(
            verify_and_record(&inp, "s", &path, 19, 1),
            Err(VerifyError::InvalidRetention)
        );
        assert_eq!(verify_and_record(&inp, "s", &path, 20, 1), Ok(()));
        assert_eq!(
            verify_and_record(&inp, "s", &path, 20, 1),
            Err(VerifyError::ReplayDetected)
        );
        assert_eq!(
            verify_and_record(&inp, "other", &path, 20, 1),
            Err(VerifyError::ReplayCacheSaturated)
        );
        inp.now = 120;
        inp.max_skew_secs = 20;
        assert_eq!(
            verify_and_record(&inp, "s", &path, 40, 1),
            Err(VerifyError::ReplayDetected)
        );
        assert_eq!(
            verify_and_record(&inp, "other", &path, 40, 1),
            Err(VerifyError::ReplayCacheSaturated)
        );
    }
    /// Schema generation counter and the plan used to prune expired entries.
    fn schema_state(path: &Path) -> (i64, String) {
        let db = rusqlite::Connection::open(path).unwrap();
        let version = db
            .query_row("PRAGMA schema_version", [], |row| row.get(0))
            .unwrap();
        let plan = db
            .query_row(
                "EXPLAIN QUERY PLAN DELETE FROM replay WHERE expires_at < 0",
                [],
                |row| row.get(3),
            )
            .unwrap();
        (version, plan)
    }

    #[test]
    fn expiry_is_indexed_and_schema_is_created_once() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("replay.sqlite3");
        // A store written before the index existed is upgraded in place.
        rusqlite::Connection::open(&path)
            .unwrap()
            .execute(CREATE_TABLE, [])
            .unwrap();
        let msg = SignedMessage {
            delivery_id: Some("id"),
            timestamp: 100,
            body: b"body",
        };
        let mac = hmac::sign(
            &hmac::Key::new(hmac::HMAC_SHA256, b"secret"),
            &encode_signed_message(SignatureProfile::SvixV1, &msg).unwrap(),
        );
        let sigs = [("v1", mac.as_ref())];
        let inp = signed(SignatureProfile::SvixV1, msg, &sigs);
        assert_eq!(verify_and_record(&inp, "a", &path, 20, 10), Ok(()));
        let (version, plan) = schema_state(&path);
        assert!(plan.contains("replay_expires_at"), "{plan}");
        assert_eq!(verify_and_record(&inp, "b", &path, 20, 10), Ok(()));
        assert_eq!(schema_state(&path).0, version);
    }

    #[test]
    fn corrupt_store_fails_closed() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("bad.sqlite3");
        std::fs::write(&path, b"not a sqlite database").unwrap();
        let msg = SignedMessage {
            delivery_id: None,
            timestamp: 100,
            body: b"body",
        };
        let mac = hmac::sign(
            &hmac::Key::new(hmac::HMAC_SHA256, b"secret"),
            &encode_signed_message(SignatureProfile::TimestampBodyV1, &msg).unwrap(),
        );
        let sigs = [("v1", mac.as_ref())];
        let inp = signed(SignatureProfile::TimestampBodyV1, msg, &sigs);
        assert_eq!(
            verify_and_record(&inp, "s", &path, 20, 1),
            Err(VerifyError::ReplayStoreUnavailable)
        );
    }
    proptest! {
        #[test]
        fn fixed_profile_framing_is_injective(id1 in "[a-zA-Z0-9_-]{1,20}", id2 in "[a-zA-Z0-9_-]{1,20}", t1 in any::<u64>(), t2 in any::<u64>(), body1 in proptest::collection::vec(any::<u8>(), 0..30), body2 in proptest::collection::vec(any::<u8>(), 0..30)) {
            let a = SignedMessage { delivery_id: Some(&id1), timestamp:t1, body:&body1 };
            let b = SignedMessage { delivery_id: Some(&id2), timestamp:t2, body:&body2 };
            if encode_signed_message(SignatureProfile::SvixV1, &a).unwrap() == encode_signed_message(SignatureProfile::SvixV1, &b).unwrap() {
                prop_assert_eq!((&id1,t1,&body1),(&id2,t2,&body2));
            }
            let a = SignedMessage { delivery_id: None, timestamp:t1, body:&body1 };
            let b = SignedMessage { delivery_id: None, timestamp:t2, body:&body2 };
            if encode_signed_message(SignatureProfile::TimestampBodyV1, &a).unwrap() == encode_signed_message(SignatureProfile::TimestampBodyV1, &b).unwrap() {
                prop_assert_eq!((t1,body1),(t2,body2));
            }
        }
    }
}
