//! Validate the capture inputs against recorded SHA-256 digests.
use noko_registry::wfhistory::chunks::sha256;
use serde::Deserialize;
use std::{collections::BTreeMap, path::Path};

/// Capture metadata and the digests of all capture logic.
#[derive(Debug, Deserialize)]
pub struct Provenance {
    pub digests: BTreeMap<String, String>,
}

/// Reject missing, changed, or unexpected capture inputs.
pub fn verify(root: &Path, provenance: &Provenance) -> Result<(), String> {
    const INPUTS: [&str; 5] = [
        "crates/tooling/noko-formal-harness/src/interop/normalize.rs",
        "scripts/interop/capture.sh",
        "scripts/interop/scenarios/history.sh",
        "scripts/interop/scenarios/package.sh",
        "scripts/interop/scenarios/session.sh",
    ];
    if provenance.digests.len() != INPUTS.len() {
        return Err("unexpected or missing capture input digest".into());
    }
    for path in INPUTS {
        let expected = provenance
            .digests
            .get(path)
            .ok_or_else(|| format!("missing digest: {path}"))?;
        let bytes = std::fs::read(root.join(path)).map_err(|e| format!("read {path}: {e}"))?;
        if sha256(&bytes) != *expected {
            return Err(format!("digest mismatch: {path}"));
        }
    }
    Ok(())
}
