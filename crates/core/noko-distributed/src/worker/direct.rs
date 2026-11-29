//! Operator-provided execution for non-plugin nodes and raw requests.
use crate::model::NodeRequest;
use noko_fsafe::Root;
use noko_session::contracts::{AdapterFuture, NodeOutcome};
use noko_workflow::{model::PluginId, plugin::AuthorizedPluginTarget};
use serde::Deserialize;
use serde_json::Value;
use tokio_util::sync::CancellationToken;

/// Event produced by an operator adapter for relay through the controller.
#[derive(Debug, Clone)]
pub struct WorkerEvent {
    pub kind: String,
    pub payload: Value,
}

/// Bounded sender for events produced during a worker execution.
pub type WorkerEventSender = tokio::sync::mpsc::Sender<WorkerEvent>;

/// The worker operator decides which non-plugin jobs the host can execute.
pub trait WorkerNodeExecutor: Send + Sync {
    fn execute_node<'a>(
        &'a self,
        root: &'a Root,
        request: &'a NodeRequest,
        cancel: CancellationToken,
    ) -> AdapterFuture<'a, NodeOutcome>;
    fn execute_raw<'a>(
        &'a self,
        root: &'a Root,
        request: &'a Value,
        cancel: CancellationToken,
    ) -> AdapterFuture<'a, NodeOutcome>;

    /// Execute a node with an optional event relay.
    fn execute_node_with_events<'a>(
        &'a self,
        root: &'a Root,
        request: &'a NodeRequest,
        cancel: CancellationToken,
        _events: Option<WorkerEventSender>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_node(root, request, cancel)
    }

    /// Execute a raw request with an optional event relay.
    fn execute_raw_with_events<'a>(
        &'a self,
        root: &'a Root,
        request: &'a Value,
        cancel: CancellationToken,
        _events: Option<WorkerEventSender>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_raw(root, request, cancel)
    }
}

/// Wire descriptor for a direct (non-workflow) plugin job.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct RawPlugin {
    #[serde(default)]
    pub kind: Option<String>,
    pub plugin_id: String,
    pub workspace: String,
    pub operation_id: String,
    #[serde(default)]
    pub input: Value,
    #[serde(default)]
    pub preflight_plugin_target: Option<RawTarget>,
    #[serde(default)]
    pub version: Option<String>,
    #[serde(default)]
    pub integrity_digest: Option<String>,
}
#[derive(Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub(super) enum RawTarget {
    BuiltIn {
        canonical_id: PluginId,
    },
    ManifestAction {
        package_id: String,
        action_name: String,
        version: String,
        integrity_digest: String,
    },
}
impl From<RawTarget> for AuthorizedPluginTarget {
    fn from(target: RawTarget) -> Self {
        match target {
            RawTarget::BuiltIn { canonical_id } => Self::BuiltIn { canonical_id },
            RawTarget::ManifestAction {
                package_id,
                action_name,
                version,
                integrity_digest,
            } => Self::ManifestAction {
                package_id,
                action_name,
                version,
                integrity_digest,
            },
        }
    }
}
