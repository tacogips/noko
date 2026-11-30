//! Typed inheritance resolution over bundle readers.

use std::{
    collections::{BTreeMap, BTreeSet},
    path::PathBuf,
};

use noko_workflow::{
    inherit::{InheritanceError, resolve_extends},
    model::{AuthoredWorkflow, WorkflowId},
};
use thiserror::Error;

use super::loader::{BundleReader, LoadError};

/// An already selected bundle and the canonical identity of its source directory.
///
/// The caller is responsible for selecting and pinning the directory within its
/// registry scope before constructing this value.
pub struct BundleLayer {
    /// Reader for this layer's workflow and assets.
    pub reader: BundleReader,
    /// Canonical source directory, used to identify the layer in diagnostics.
    pub canonical_dir: PathBuf,
}

/// Inheritance resolution failed.
#[derive(Debug, Error)]
pub enum ResolveError {
    /// A layer could not be read or decoded.
    #[error(transparent)]
    Load(#[from] LoadError),
    /// The selected document did not have the requested workflow ID.
    #[error("workflow ID does not match selected registry entry")]
    MismatchedId,
    /// An ID or source marker appeared twice in the ancestry.
    #[error("workflow inheritance cycle at {0}")]
    Cycle(String),
    /// A source locator was not absolute and normalized.
    #[error("invalid canonical source directory")]
    InvalidDirectory,
    /// Typed inheritance validation or merge failed.
    #[error(transparent)]
    Inheritance(#[from] InheritanceError),
}

/// Read and merge a selected workflow and its parents from pinned readers.
///
/// Parent lookup is provided by the registry and must apply its normal scope,
/// activation and containment checks. Overlay readers never fall back to disk.
pub fn resolve_workflow(
    root: BundleLayer,
    expected_id: Option<&WorkflowId>,
    max_bytes: u64,
    mut resolve_parent: impl FnMut(&WorkflowId) -> Result<BundleLayer, ResolveError>,
) -> Result<AuthoredWorkflow, ResolveError> {
    let mut current = root;
    let mut expected = expected_id.cloned();
    let mut entries = BTreeMap::new();
    let mut markers = BTreeSet::new();
    let mut root_id = None;
    loop {
        use std::path::Component;
        if !current.canonical_dir.is_absolute()
            || current
                .canonical_dir
                .components()
                .any(|c| matches!(c, Component::ParentDir | Component::CurDir))
        {
            return Err(ResolveError::InvalidDirectory);
        }
        let workflow = current.reader.workflow(max_bytes)?;
        if expected.as_ref().is_some_and(|id| id != &workflow.id) {
            return Err(ResolveError::MismatchedId);
        }
        let marker = format!("{}@{}", workflow.id, current.canonical_dir.display());
        if entries.contains_key(&workflow.id) || !markers.insert(marker.clone()) {
            return Err(ResolveError::Cycle(marker));
        }
        if entries.is_empty() {
            root_id = Some(workflow.id.clone());
        }
        let parent = workflow.extends.clone();
        entries.insert(workflow.id.clone(), workflow);
        match parent {
            Some(id) => {
                current = resolve_parent(&id)?;
                expected = Some(id);
            }
            None => break,
        }
    }
    let root_id = root_id.ok_or(ResolveError::InvalidDirectory)?;
    Ok(resolve_extends(&root_id, &entries)?)
}
