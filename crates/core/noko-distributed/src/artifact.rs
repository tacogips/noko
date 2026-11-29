//! Validate complete export contracts before creating artifact files.
use std::{collections::BTreeSet, path::Path};

use noko_fsafe::{PrivateDirOptions, Root, ensure_private_dir};
use noko_workflow::placement::validate_placement;
use ring::digest::{SHA256, digest};

use crate::model::{JobOutcome, JobRequest, JobResult, ReturnedArtifact};

/// A validated artifact, named by its controller-computed digest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidatedArtifact {
    pub path: String,
    pub digest: String,
    pub bytes: Vec<u8>,
}

fn hex_digest(bytes: &[u8]) -> String {
    digest(&SHA256, bytes)
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// Check the entire result without performing any filesystem mutations.
pub fn validate_artifacts(
    request: &JobRequest,
    result: &JobResult,
) -> Result<Vec<ValidatedArtifact>, &'static str> {
    if result.artifacts.len() > 16
        || result
            .artifacts
            .iter()
            .try_fold(0usize, |sum, item| sum.checked_add(item.bytes.len()))
            .is_none_or(|size| size > 512 * 1024)
    {
        return Err("artifact capacity exceeded");
    }
    if serde_json::to_vec(result)
        .map_err(|_| "invalid result")?
        .len()
        > 1024 * 1024
    {
        return Err("result exceeds payload limit");
    }
    let expected: BTreeSet<&str> = match (request, result.outcome) {
        (JobRequest::Typed(node), JobOutcome::Succeeded) => {
            let mut placement = node.placement.clone();
            placement.exports.clone_from(&node.exports);
            validate_placement(&placement).map_err(|_| "invalid exports")?;
            node.exports.iter().map(String::as_str).collect()
        }
        _ => {
            if !result.artifacts.is_empty() {
                return Err("artifacts forbidden for this result");
            }
            BTreeSet::new()
        }
    };
    let mut actual = BTreeSet::new();
    let mut validated = Vec::with_capacity(result.artifacts.len());
    for ReturnedArtifact {
        path,
        bytes,
        digest,
    } in &result.artifacts
    {
        if !actual.insert(path.as_str()) || !expected.contains(path.as_str()) {
            return Err("unexpected or duplicate artifact");
        }
        let computed = hex_digest(bytes);
        if digest != &computed {
            return Err("artifact digest mismatch");
        }
        validated.push(ValidatedArtifact {
            path: path.clone(),
            digest: computed,
            bytes: bytes.clone(),
        });
    }
    if actual != expected {
        return Err("missing artifact");
    }
    Ok(validated)
}

/// Persist only already-authorized content in a private, no-follow directory.
pub fn materialize_authorized(
    path: &Path,
    artifacts: &[ValidatedArtifact],
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    if artifacts.is_empty() {
        return Ok(());
    }
    for artifact in artifacts {
        if artifact.digest != hex_digest(&artifact.bytes) {
            return Err("artifact digest mismatch".into());
        }
    }
    ensure_private_dir(path, &PrivateDirOptions::default())?;
    let root = Root::open(path, true, None)?;
    for artifact in artifacts {
        root.write_atomic(&artifact.digest, &artifact.bytes, 0o600)?;
    }
    Ok(())
}
