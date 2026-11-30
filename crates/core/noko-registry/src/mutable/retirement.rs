//! Restartable removal of authenticated transaction artifacts.
use super::{replacement, store::MutableError};
use noko_fsafe::{Root, SyncMode};
use serde::{Deserialize, Serialize};

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Proof {
    pub path: String,
    pub source: String,
    pub dev: u64,
    pub ino: u64,
}

pub(super) fn preflight_namespace(
    state: &Root,
    proofs: &[(&str, Option<&Proof>)],
) -> Result<(), MutableError> {
    if !replacement::exists(state, "retirement")? {
        if proofs.iter().any(|(_, proof)| proof.is_some()) {
            return Err(MutableError::RecoveryRequired);
        }
        return Ok(());
    }
    let root = state.open_dir("retirement")?;
    replacement::private_directory(&root)?;
    for name in root.names_at("")? {
        if !proofs
            .iter()
            .any(|(id, proof)| *id == name && proof.is_some())
        {
            return Err(MutableError::RecoveryRequired);
        }
    }
    Ok(())
}

pub(super) fn observe(
    state: &Root,
    id: &str,
    source: &str,
    proof: Option<&Proof>,
    terminal: bool,
) -> Result<(), MutableError> {
    let Some(proof) = proof else {
        return Ok(());
    };
    if !terminal || proof.path != format!("retirement/{id}") || proof.source != source {
        return Err(MutableError::RecoveryRequired);
    }
    let source_root = state.open_dir(source)?;
    let retired_root = state.open_dir("retirement")?;
    replacement::private_directory(&retired_root)?;
    let source_exists = replacement::exists(&source_root, id)?;
    let retired_exists = replacement::exists(&retired_root, id)?;
    if source_exists && retired_exists {
        return Err(MutableError::RecoveryRequired);
    }
    for root in [&source_root, &retired_root] {
        if replacement::exists(root, id)? {
            let identity = root.open_dir(id)?.identity();
            if identity.dev != proof.dev || identity.ino != proof.ino {
                return Err(MutableError::RecoveryRequired);
            }
        }
    }
    Ok(())
}

pub(super) fn proof(state: &Root, id: &str, source: &str) -> Result<Option<Proof>, MutableError> {
    let root = state.open_dir(source)?;
    if !replacement::exists(&root, id)? {
        return Ok(None);
    }
    let identity = root.open_dir(id)?.identity();
    Ok(Some(Proof {
        path: format!("retirement/{id}"),
        source: source.into(),
        dev: identity.dev,
        ino: identity.ino,
    }))
}

pub(super) fn remove(
    state: &Root,
    id: &str,
    source: &str,
    proof: &Proof,
    renamed: impl FnOnce() -> Result<(), MutableError>,
) -> Result<(), MutableError> {
    observe(state, id, source, Some(proof), true)?;
    let src = state.open_dir(source)?;
    let retired = state.open_dir("retirement")?;
    if replacement::exists(&src, id)? {
        state.rename_exclusive(&format!("{source}/{id}"), &proof.path)?;
    }
    src.sync_dir(SyncMode::StandardFsync)?;
    retired.sync_dir(SyncMode::StandardFsync)?;
    renamed()?;
    observe(state, id, source, Some(proof), true)?;
    if replacement::exists(&retired, id)? {
        retired.remove_sealed_tree(id)?;
    }
    retired.sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}
