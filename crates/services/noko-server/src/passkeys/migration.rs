//! Explicit Riela V1 credential cutover using typed WebAuthn keys.

use std::collections::{BTreeMap, HashSet};

use base64::{
    Engine as _,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use ciborium::{Value, de::from_reader_with_recursion_limit};
use noko_flock::LockFile;
use noko_fsafe::{Identity, Root};
use serde::{Deserialize, de::IgnoredAny};
use uuid::Uuid;
use webauthn_rs::prelude::{
    AttestationFormat, COSEAlgorithm, COSEKey, COSEKeyType, Credential as WebauthnCredential,
    ECDSACurve, ParsedAttestation, Passkey,
};
use webauthn_rs_core::proto::{RegisteredExtensions, UserVerificationPolicy};

use super::{
    PasskeyError,
    storage::{Credential, MAX_CREDENTIALS, MAX_USERS, User, valid_name},
};

const MAX_COSE_BYTES: usize = 2048;
const MAX_CREDENTIAL_ID: usize = 1023;

/// Counts from one completed migration. Revoked credentials are included.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LegacyMigration {
    pub users: usize,
    pub credentials: usize,
    pub invitations_requiring_reissue: usize,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LegacyState {
    version: u8,
    origin: String,
    users: Vec<LegacyUser>,
    invitations: BTreeMap<String, IgnoredAny>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LegacyUser {
    id: String,
    name: String,
    enabled: bool,
    credentials: Vec<LegacyCredential>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct LegacyCredential {
    id: String,
    public_key: String,
    sign_count: u32,
    backup_eligible: bool,
    revoked: bool,
}

pub(super) fn decode(
    bytes: &[u8],
    origin: &str,
) -> Result<(Vec<User>, LegacyMigration), PasskeyError> {
    let old: LegacyState =
        serde_json::from_slice(bytes).map_err(|_| PasskeyError::MigrationUnsupported)?;
    if old.origin != origin {
        return Err(PasskeyError::OriginMismatch);
    }
    if old.version != 1 || old.users.len() > MAX_USERS {
        return Err(PasskeyError::MigrationUnsupported);
    }

    let mut handles = HashSet::new();
    let mut users = Vec::with_capacity(old.users.len());
    let mut credentials = 0;
    for user in old.users {
        let handle = legacy_handle(&user.id)?;
        if !handles.insert(handle)
            || !valid_name(&user.name)
            || user.credentials.len() > MAX_CREDENTIALS
        {
            return Err(PasskeyError::MigrationUnsupported);
        }
        let keys = user
            .credentials
            .into_iter()
            .map(|legacy| decode_credential(legacy, handle))
            .collect::<Result<Vec<_>, _>>()?;
        credentials += keys.len();
        users.push(User {
            id: Uuid::new_v4(),
            name: user.name,
            enabled: user.enabled,
            credentials: keys,
        });
    }
    let summary = LegacyMigration {
        users: users.len(),
        credentials,
        invitations_requiring_reissue: old.invitations.len(),
    };
    Ok((users, summary))
}

fn legacy_handle(raw: &str) -> Result<[u8; 32], PasskeyError> {
    if raw.len() != 43 {
        return Err(PasskeyError::MigrationUnsupported);
    }
    URL_SAFE_NO_PAD
        .decode(raw)
        .ok()
        .and_then(|decoded| decoded.try_into().ok())
        .ok_or(PasskeyError::MigrationUnsupported)
}

fn decode_credential(old: LegacyCredential, handle: [u8; 32]) -> Result<Credential, PasskeyError> {
    let cred_id = URL_SAFE_NO_PAD
        .decode(&old.id)
        .ok()
        .filter(|id| (1..=MAX_CREDENTIAL_ID).contains(&id.len()))
        .ok_or(PasskeyError::MigrationUnsupported)?;
    let cred = decode_cose(&old.public_key)?;
    // The V1 ceremony enforced user verification and recorded eligibility.
    // It did not record live backup state, which the first assertion updates.
    let key = Passkey::from(WebauthnCredential {
        cred_id,
        cred,
        counter: old.sign_count,
        transports: None,
        user_verified: true,
        backup_eligible: old.backup_eligible,
        backup_state: false,
        registration_policy: UserVerificationPolicy::Required,
        extensions: RegisteredExtensions::none(),
        attestation: ParsedAttestation::default(),
        attestation_format: AttestationFormat::None,
    });
    Ok(Credential {
        id: old.id,
        key,
        revoked: old.revoked,
        sign_count: old.sign_count,
        backup_eligible: old.backup_eligible,
        legacy_user_handle: Some(handle),
    })
}

fn decode_cose(encoded: &str) -> Result<COSEKey, PasskeyError> {
    let bytes = STANDARD
        .decode(encoded)
        .ok()
        .filter(|bytes| bytes.len() <= MAX_COSE_BYTES)
        .ok_or(PasskeyError::MigrationUnsupported)?;
    // Check the original CBOR for duplicate labels before an ordered map can
    // collapse them. Pass the complete unmodified key to the typed parser.
    let mut rest = bytes.as_slice();
    let value: Value = from_reader_with_recursion_limit(&mut rest, 16)
        .map_err(|_| PasskeyError::MigrationUnsupported)?;
    let Some(entries) = value.as_map() else {
        return Err(PasskeyError::MigrationUnsupported);
    };
    let labels: HashSet<i128> = entries
        .iter()
        .map(|(label, _)| label.as_integer().map(i128::from))
        .collect::<Option<_>>()
        .ok_or(PasskeyError::MigrationUnsupported)?;
    if !rest.is_empty() || entries.len() != labels.len() {
        return Err(PasskeyError::MigrationUnsupported);
    }
    let cose: serde_cbor_2::Value =
        serde_cbor_2::from_slice(&bytes).map_err(|_| PasskeyError::MigrationUnsupported)?;
    let key = COSEKey::try_from(&cose).map_err(|_| PasskeyError::MigrationUnsupported)?;
    // COSE parsing alone does not ensure the pinned library can verify assertions
    // for the advertised algorithm, in particular ES512/P-521.
    let required_labels = match (&key.type_, &key.key) {
        (COSEAlgorithm::ES256, COSEKeyType::EC_EC2(ec)) if ec.curve == ECDSACurve::SECP256R1 => 5,
        (COSEAlgorithm::ES384, COSEKeyType::EC_EC2(ec)) if ec.curve == ECDSACurve::SECP384R1 => 5,
        (COSEAlgorithm::RS256, COSEKeyType::RSA(_)) => 4,
        _ => return Err(PasskeyError::MigrationUnsupported),
    };
    if labels.len() != required_labels {
        return Err(PasskeyError::MigrationUnsupported);
    }
    Ok(key)
}

#[cfg(unix)]
pub(super) fn lock_legacy(root: &Root) -> Result<(LockFile, Identity), PasskeyError> {
    use std::{fs::File, os::unix::fs::MetadataExt};

    use noko_flock::LockMode;
    use rustix::fs::{Mode, OFlags, open, openat};

    use super::storage::{LOCK, require_lock};

    let failure = PasskeyError::StoreUnavailable;
    let expected = root.stat_at(LOCK).map_err(|_| failure)?.info.identity;
    require_lock(root, expected)?;
    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let directory = root.stable_path().map_err(|_| failure)?;
    let directory = open(directory, flags | OFlags::DIRECTORY, Mode::empty())
        .map(File::from)
        .map_err(|_| failure)?;
    let info = directory.metadata().map_err(|_| failure)?;
    let identity = root.identity();
    if info.dev() != identity.dev || info.ino() != identity.ino {
        return Err(failure);
    }
    let file = openat(directory, LOCK, flags | OFlags::NONBLOCK, Mode::empty())
        .map(File::from)
        .map_err(|_| failure)?;
    let info = file.metadata().map_err(|_| failure)?;
    if info.dev() != expected.dev || info.ino() != expected.ino {
        return Err(failure);
    }
    let lock = LockFile::from_file(file);
    if !lock.try_lock(LockMode::Shared).map_err(|_| failure)? {
        return Err(failure);
    }
    require_lock(root, expected)?;
    Ok((lock, expected))
}

#[cfg(not(unix))]
pub(super) fn lock_legacy(_: &Root) -> Result<(LockFile, Identity), PasskeyError> {
    Err(PasskeyError::StoreUnavailable)
}
