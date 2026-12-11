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

use crate::runner::ExternalResolver;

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
    /// Serves workflows the package does not declare, as package run does.
    external: Option<&'a dyn ExternalResolver>,
}
impl PackageNodes<'_> {
    /// The host resolver, only for a workflow outside this package.
    fn outside(&self, workflow: &str) -> Option<&dyn ExternalResolver> {
        self.external
            .filter(|_| !self.view.workflows.iter().any(|e| e.id == workflow))
    }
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
        if let Some(external) = self.outside(workflow) {
            return external.check_activation(workflow);
        }
        self.path(workflow).map(|_| ())
    }
    fn load_node(&self, workflow: &str, node_id: &str) -> Result<Value, NodeRefError> {
        if let Some(external) = self.outside(workflow) {
            return external.load_node(workflow, node_id);
        }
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
    // An external source reads and materializes in one capture; keep it whole.
    fn load_materialized_node(&self, workflow: &str, node_id: &str) -> Result<Value, NodeRefError> {
        if let Some(external) = self.outside(workflow) {
            return external.load_materialized_node(workflow, node_id);
        }
        self.materialize_node(workflow, self.load_node(workflow, node_id)?)
    }
    fn materialize_node(&self, workflow: &str, mut node: Value) -> Result<Value, NodeRefError> {
        if let Some(external) = self.outside(workflow) {
            return external.materialize_node(workflow, node);
        }
        let path = self.path(workflow)?;
        let origin =
            source(self.root, path).map_err(|error| NodeRefError::Source(error.to_string()))?;
        materialize_payload(&mut node, &origin, LIMIT)
            .map_err(|error| NodeRefError::Source(error.to_string()))?;
        Ok(node)
    }
}

/// Infer backends, resolving parents and node references inside the package
/// first and then through the host's resolver.
pub(super) fn infer(
    root: &Root,
    view: &PackageManifestView,
    external: Option<&dyn ExternalResolver>,
) -> Result<Vec<String>, BundleError> {
    let nodes = PackageNodes {
        root,
        view,
        external,
    };
    let mut backends = BTreeSet::new();
    for workflow in &view.workflows {
        let path = workflow.path.to_str().ok_or(BundleError::InvalidPayload)?;
        let bundle = load_bundle(source(root, path)?, None, None, LIMIT, &nodes, |id| {
            if let Some(external) = external
                && !view.workflows.iter().any(|entry| entry.id == id.as_str())
            {
                return external.parent(id.as_str());
            }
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

#[cfg(test)]
mod tests {
    use super::*;
    use noko_registry::{IntegrityStatus, PackageKind};

    /// Serves only the combined read; the split reads would be two captures.
    struct Combined;
    impl SharedNodeSource for Combined {
        fn check_activation(&self, _: &str) -> Result<(), NodeRefError> {
            Ok(())
        }
        fn load_node(&self, _: &str, _: &str) -> Result<Value, NodeRefError> {
            Err(NodeRefError::Source("split read".into()))
        }
        fn load_materialized_node(&self, _: &str, node: &str) -> Result<Value, NodeRefError> {
            Ok(Value::String(node.into()))
        }
    }
    impl ExternalResolver for Combined {
        fn parent(&self, _: &str) -> Result<BundleSource, BundleError> {
            Err(BundleError::InvalidPayload)
        }
    }

    #[test]
    fn an_external_node_is_read_and_materialized_in_one_call()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let root = Root::open(&dir.path().canonicalize()?, true, None)?;
        let view = PackageManifestView {
            name: "package".into(),
            version: "1.0.0".into(),
            kind: PackageKind::Workflow,
            workflows: Vec::new(),
            integrity: IntegrityStatus::Unverified,
            plugin_actions: Vec::new(),
        };
        let nodes = PackageNodes {
            root: &root,
            view: &view,
            external: Some(&Combined),
        };
        assert_eq!(
            nodes.load_materialized_node("outside", "node")?,
            Value::String("node".into())
        );
        Ok(())
    }
}
