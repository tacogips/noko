//! Readers used when replaying retained Riela file compatibility captures.
use noko_pkg::manifest::{ManifestSource, WorkflowManifest};
use noko_registry::bundle::loader::BundleReader;
use std::path::Path;

/// Decode a legacy workflow package manifest using the production parser.
pub fn read_manifest(bytes: &[u8]) -> Result<WorkflowManifest, String> {
    WorkflowManifest::decode(bytes, ManifestSource::Riela).map_err(|error| error.to_string())
}

/// Read and decode a workflow definition using the production bundle reader.
pub fn read_workflow(path: &Path) -> Result<noko_workflow::model::AuthoredWorkflow, String> {
    BundleReader::open(path)
        .and_then(|reader| reader.workflow(16 * 1024 * 1024))
        .map_err(|error| error.to_string())
}
