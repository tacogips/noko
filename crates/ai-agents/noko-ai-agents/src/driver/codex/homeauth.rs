//! Validated credential candidates and write-back decision rules.

use std::{
    io::{Read, Seek, SeekFrom},
    os::fd::OwnedFd,
};

use ring::digest::{SHA256, digest};
use zeroize::Zeroizing;

use super::home::validate_auth_file;
use crate::{core::CodexError, executor::AclProbe};

const MAX_AUTH_BYTES: u64 = 1_048_576;

/// A validated private credential candidate. Its bytes are cleared on drop.
pub struct AuthCandidate {
    bytes: Zeroizing<Vec<u8>>,
    pub digest: [u8; 32],
}

impl AuthCandidate {
    pub fn bytes(&self) -> &[u8] {
        &self.bytes
    }
}

/// Validate metadata and ACL before reading a bounded, nonempty JSON object.
pub fn read_candidate(fd: OwnedFd, probe: &dyn AclProbe) -> Result<AuthCandidate, CodexError> {
    validate_auth_file(&fd, probe, true)?;
    let mut data = Zeroizing::new(Vec::new());
    let mut file = std::fs::File::from(fd);
    file.seek(SeekFrom::Start(0))
        .map_err(|_| CodexError::InvalidParams("untrusted authentication source".into()))?;
    file.take(MAX_AUTH_BYTES + 1)
        .read_to_end(&mut data)
        .map_err(|_| CodexError::InvalidParams("untrusted authentication source".into()))?;
    if data.len() as u64 > MAX_AUTH_BYTES {
        return Err(CodexError::InvalidParams(
            "untrusted authentication source".into(),
        ));
    }
    let parsed: serde_json::Value = serde_json::from_slice(&data)
        .map_err(|_| CodexError::InvalidParams("untrusted authentication source".into()))?;
    if !parsed.as_object().is_some_and(|object| !object.is_empty()) {
        return Err(CodexError::InvalidParams(
            "untrusted authentication source".into(),
        ));
    }
    let mut fingerprint = [0; 32];
    fingerprint.copy_from_slice(digest(&SHA256, &data).as_ref());
    Ok(AuthCandidate {
        bytes: data,
        digest: fingerprint,
    })
}

/// Action chosen after validating the source and, where needed, the live destination.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DigestDecision {
    NoWrite,
    Publish,
    ConfirmDurability,
    Conflict,
}

/// The unchanged candidate takes precedence even when the destination was refreshed.
pub fn decide_digest(baseline: [u8; 32], candidate: [u8; 32], live: [u8; 32]) -> DigestDecision {
    if candidate == baseline {
        DigestDecision::NoWrite
    } else if live == baseline {
        DigestDecision::Publish
    } else if live == candidate {
        DigestDecision::ConfirmDurability
    } else {
        DigestDecision::Conflict
    }
}
