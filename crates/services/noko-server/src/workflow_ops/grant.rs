//! Values provisioned by the host, never deserialized from workflow inputs.
use noko_workflow::model::WorkflowId;
use std::{collections::BTreeSet, sync::Arc};

/// Registry provenance pinned to the admitted workflow definition.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PinnedWorkflow {
    pub origin_id: String,
    pub mutable_registry_digest: String,
    pub definition_revision: String,
}
/// Host ceiling on generated workflow requests.
#[derive(Clone, Debug)]
pub struct CreatePolicy {
    pub backend_models: BTreeSet<(String, String)>,
    pub id_prefix: String,
    pub max_prompt_bytes: usize,
    /// Trusted resources, never deserialized from authored workflow configuration.
    pub host: Option<Arc<super::CreateHostResources>>,
}
/// Marker for a host-provisioned private container backend.
pub trait PrivateBackend: Send + Sync {}
/// Private execution authority, available only through a host backend handle.
#[derive(Clone)]
pub struct PrivatePolicy {
    pub backend: Arc<dyn PrivateBackend>,
    /// Host-owned launcher; absence denies dispatch.
    pub host: Option<Arc<super::PrivateHostResources>>,
}
/// Authority bound to one owner and workflow launch.
#[derive(Clone)]
pub struct WorkflowOpsGrant {
    pub owner: String,
    pub workflow_id: WorkflowId,
    pub pinned: Option<PinnedWorkflow>,
    pub allowed: BTreeSet<String>,
    pub create: Option<CreatePolicy>,
    pub private: Option<PrivatePolicy>,
    pub nested_depth_remaining: u8,
}
impl WorkflowOpsGrant {
    /// Child operations must not inherit the parent's workflow-operation authority.
    #[must_use]
    pub fn child(&self, workflow_id: WorkflowId) -> Option<Self> {
        Some(Self {
            owner: self.owner.clone(),
            workflow_id,
            pinned: None,
            allowed: BTreeSet::new(),
            create: None,
            private: None,
            nested_depth_remaining: self.nested_depth_remaining.checked_sub(1)?,
        })
    }
}
