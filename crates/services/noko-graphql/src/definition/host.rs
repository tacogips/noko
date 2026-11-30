//! Concrete authority for host-registered sources beneath a pinned filesystem root.
use super::{DefinitionAuthority, DefinitionEdit, DefinitionPrincipal};
use noko_fsafe::Root;
use noko_registry::{
    bundle::{
        loader::AuthoredOverlay,
        noderef::{NodeRefError, SharedNodeSource},
        resolved::{BundleError, BundleSource, ResolvedBundle, load_bundle},
    },
    definition::{Document, service::AtomicSourceExporter},
};
use serde_json::Value;
use std::{collections::BTreeMap, sync::Arc};

/// Host-owned principal policy and bounded disclosure of definition and audit data.
pub trait DefinitionHostPolicy: Send + Sync + 'static {
    fn authorize(&self, principal: &DefinitionPrincipal, workflow: &str) -> bool;
    fn project(&self, principal: &DefinitionPrincipal, document: &Value) -> Option<Value>;
    fn project_audit(
        &self,
        principal: &DefinitionPrincipal,
        actor: &str,
        reason: &str,
    ) -> Option<(String, String)>;
}

/// Host-approved opaque names mapped to paths beneath an already pinned root.
/// External workflow references and publication to the source fail closed.
pub struct PinnedDefinitionAuthority {
    root: Arc<Root>,
    sources: BTreeMap<String, String>,
    policy: Arc<dyn DefinitionHostPolicy>,
    max_bytes: u64,
    exporters: BTreeMap<String, (Root, Arc<dyn AtomicSourceExporter + Send + Sync>)>,
}
impl PinnedDefinitionAuthority {
    #[must_use]
    pub fn new(
        root: Arc<Root>,
        sources: BTreeMap<String, String>,
        policy: Arc<dyn DefinitionHostPolicy>,
        max_bytes: u64,
    ) -> Self {
        Self {
            root,
            sources,
            policy,
            max_bytes,
            exporters: BTreeMap::new(),
        }
    }
    /// Install an explicitly authorized whole-tree transaction for a registered source.
    pub fn with_exporter(
        mut self,
        key: &str,
        exporter: Arc<dyn AtomicSourceExporter + Send + Sync>,
    ) -> Option<Self> {
        let relative = self.sources.get(key)?;
        let source = self.root.open_dir(relative).ok()?;
        self.exporters.insert(key.to_owned(), (source, exporter));
        Some(self)
    }
    fn load(&self, source: BundleSource) -> Option<ResolvedBundle> {
        load_bundle(
            source.with_definition_capture(),
            None,
            None,
            self.max_bytes,
            &NoShared,
            |_| {
                Err(BundleError::Shared(NodeRefError::Source(
                    "external workflow unavailable".into(),
                )))
            },
        )
        .ok()
    }
}
struct NoShared;
impl SharedNodeSource for NoShared {
    fn check_activation(&self, _: &str) -> Result<(), NodeRefError> {
        Err(NodeRefError::Source("external workflow unavailable".into()))
    }
    fn load_node(&self, _: &str, _: &str) -> Result<Value, NodeRefError> {
        Err(NodeRefError::Source("external workflow unavailable".into()))
    }
}
impl DefinitionAuthority for PinnedDefinitionAuthority {
    fn resolve(&self, principal: &DefinitionPrincipal, name: &str) -> Option<String> {
        (self.sources.contains_key(name) && self.policy.authorize(principal, name))
            .then(|| name.to_owned())
    }
    fn source(&self, principal: &DefinitionPrincipal, key: &str) -> Option<ResolvedBundle> {
        if !self.policy.authorize(principal, key) {
            return None;
        }
        let relative = self.sources.get(key)?;
        self.load(BundleSource::pinned(&self.root, relative).ok()?)
    }
    fn overlay(&self, key: &str, overlay: AuthoredOverlay) -> Option<ResolvedBundle> {
        let relative = self.sources.get(key)?;
        let directory = self.root.open_dir(relative).ok()?.stable_path().ok()?;
        self.load(BundleSource::overlay(directory, overlay).ok()?)
    }
    fn project(&self, principal: &DefinitionPrincipal, document: &Value) -> Option<Value> {
        self.policy.project(principal, document)
    }
    fn project_audit(
        &self,
        principal: &DefinitionPrincipal,
        actor: &str,
        reason: &str,
    ) -> Option<(String, String)> {
        self.policy.project_audit(principal, actor, reason)
    }
    fn export_source(
        &self,
        principal: &DefinitionPrincipal,
        key: &str,
    ) -> Option<(&Root, &dyn AtomicSourceExporter)> {
        if !self.policy.authorize(principal, key) {
            return None;
        }
        let (root, exporter) = self.exporters.get(key)?;
        Some((root, exporter.as_ref()))
    }
    fn validate(&self, _: &str, document: &Value) -> bool {
        serde_json::to_vec(document)
            .ok()
            .and_then(|bytes| Document::decode(&bytes).ok())
            .is_some()
    }
    fn edit(&self, _: &str, _: &Value, _: DefinitionEdit<'_>) -> Option<Value> {
        None
    }
}
