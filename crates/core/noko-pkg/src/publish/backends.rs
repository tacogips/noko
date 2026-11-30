//! Resolve package-contained node payloads for publication backend hints.
use std::collections::BTreeSet;

use noko_fsafe::Root;
use noko_registry::{
    PackageManifestView,
    bundle::{
        loader::{BundleReader, LoadError},
        noderef::{NodeRefError, SharedNodeSource},
        resolved::{BundleError, BundleSource, load_bundle, materialize_payload},
    },
};
use serde_json::Value;

const LIMIT: u64 = 16 * 1024 * 1024;

fn source(root: &Root, relative: &str) -> Result<BundleSource, LoadError> {
    if relative.is_empty() || relative == "." {
        BundleSource::direct(&root.stable_path()?)
    } else {
        BundleSource::pinned(root, relative)
    }
}

struct PackageNodes<'a> {
    root: &'a Root,
    view: &'a PackageManifestView,
}
impl PackageNodes<'_> {
    fn path(&self, workflow: &str) -> Result<&str, NodeRefError> {
        let mut found = self
            .view
            .workflows
            .iter()
            .filter(|entry| entry.id == workflow);
        let entry = found
            .next()
            .ok_or_else(|| NodeRefError::Source("external workflow not authorized".into()))?;
        if found.next().is_some() {
            return Err(NodeRefError::Source("ambiguous workflow".into()));
        }
        entry
            .path
            .to_str()
            .ok_or_else(|| NodeRefError::Source("invalid workflow path".into()))
    }
}
impl SharedNodeSource for PackageNodes<'_> {
    fn check_activation(&self, workflow: &str) -> Result<(), NodeRefError> {
        self.path(workflow).map(|_| ())
    }
    fn load_node(&self, workflow: &str, node_id: &str) -> Result<Value, NodeRefError> {
        let read = || -> Result<Value, Box<dyn std::error::Error>> {
            let relative = self.path(workflow)?;
            let dir = if relative.is_empty() || relative == "." {
                Root::open(&self.root.stable_path()?, true, None)?
            } else {
                self.root.open_dir(relative)?
            };
            let reader = BundleReader::Disk(dir);
            let document = reader.workflow(LIMIT)?;
            if document.id.as_str() != workflow {
                return Err("workflow identity mismatch".into());
            }
            let mut nodes = document
                .node_registry
                .iter()
                .chain(&document.nodes)
                .filter(|node| node.id.as_str() == node_id);
            let node = nodes.next().ok_or("missing node")?;
            if nodes.next().is_some() {
                return Err("ambiguous node".into());
            }
            if let noko_workflow::model::NodeKind::Registry(reference) = &node.kind {
                if reference.node_file.is_some() && reference.node_ref.is_some() {
                    return Err("conflicting node sources".into());
                }
                if let Some(file) = &reference.node_file {
                    return Ok(serde_json::from_slice(&reader.read(file, LIMIT)?)?);
                }
            }
            Ok(serde_json::to_value(&node.kind)?)
        };
        read().map_err(|error| NodeRefError::Source(error.to_string()))
    }
    fn materialize_node(&self, workflow: &str, mut node: Value) -> Result<Value, NodeRefError> {
        let path = self.path(workflow)?;
        let origin =
            source(self.root, path).map_err(|error| NodeRefError::Source(error.to_string()))?;
        materialize_payload(&mut node, &origin, LIMIT)
            .map_err(|error| NodeRefError::Source(error.to_string()))?;
        Ok(node)
    }
}

pub(super) fn infer(root: &Root, view: &PackageManifestView) -> Result<Vec<String>, BundleError> {
    let nodes = PackageNodes { root, view };
    let mut backends = BTreeSet::new();
    for workflow in &view.workflows {
        let path = workflow.path.to_str().ok_or(BundleError::InvalidPayload)?;
        let bundle = load_bundle(source(root, path)?, None, None, LIMIT, &nodes, |id| {
            let path = nodes.path(id.as_str()).map_err(BundleError::Shared)?;
            Ok(source(root, path)?)
        })?;
        for payload in bundle.node_payloads.values() {
            if let Some(backend) = payload.get("executionBackend").and_then(Value::as_str) {
                backends.insert(backend.to_owned());
            }
        }
    }
    Ok(backends.into_iter().collect())
}
