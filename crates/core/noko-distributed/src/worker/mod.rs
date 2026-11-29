//! Confined, operator-authorized worker execution.
mod auth;
mod direct;
pub use direct::{WorkerEvent, WorkerEventSender, WorkerNodeExecutor};
mod loop_runner;
pub use loop_runner::WorkerLoop;

use std::{collections::BTreeSet, path::Path, sync::Arc};

use noko_fsafe::Root;
use noko_session::{
    contracts::{
        AdapterError, AdapterFuture, NodeOutcome, PluginEventSink, PluginExecutionEvent,
        PluginExecutionRequest, PluginExecutor, PluginResolver,
    },
    model::FailureKind,
};
use noko_workflow::{
    model::PluginId,
    plugin::{AuthorizedPluginTarget, PluginCatalog, ResolvedPluginAction},
};

struct PluginRelay(WorkerEventSender);

impl PluginEventSink for PluginRelay {
    fn emit<'a>(&'a self, event: PluginExecutionEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            self.0
                .send(WorkerEvent {
                    kind: event.kind,
                    payload: event.payload,
                })
                .await
                .map_err(|_| AdapterError("worker event channel closed".into()))
        })
    }
}

/// Worker-controlled plugin bindings and execution capabilities.
#[derive(Default)]
pub struct WorkerExecutor {
    pub allowed_plugins: BTreeSet<PluginId>,
    pub catalog: PluginCatalog,
    pub actions: Vec<ResolvedPluginAction>,
    pub resolver: Option<Arc<dyn PluginResolver>>,
    pub executor: Option<Arc<dyn PluginExecutor>>,
    pub node_executor: Option<Arc<dyn WorkerNodeExecutor>>,
}

/// Identity claims submitted alongside a plugin execution.
pub struct PluginClaims<'a> {
    pub plugin_id: &'a str,
    pub preflight_target: Option<&'a AuthorizedPluginTarget>,
    pub version: Option<&'a str>,
    pub integrity_digest: Option<&'a str>,
    pub placed_workflow: bool,
}

impl WorkerExecutor {
    /// Open a workspace without following symlinks in any path component.
    pub fn open_workspace(path: &Path) -> Result<Root, FailureKind> {
        Root::open(path, true, None).map_err(|_| FailureKind::PolicyBlocked)
    }

    /// Execute only a plugin authorized by the worker's own configuration.
    pub async fn execute_plugin(
        &self,
        claims: &PluginClaims<'_>,
        request: &PluginExecutionRequest,
    ) -> Result<NodeOutcome, FailureKind> {
        self.execute_plugin_with_events(claims, request, None).await
    }

    /// Execute an authorized plugin with an optional bounded event relay.
    pub async fn execute_plugin_with_events(
        &self,
        claims: &PluginClaims<'_>,
        request: &PluginExecutionRequest,
        events: Option<WorkerEventSender>,
    ) -> Result<NodeOutcome, FailureKind> {
        let target = auth::authorize(self, claims)?;
        let resolver = self.resolver.as_ref().ok_or(FailureKind::PolicyBlocked)?;
        let executor = self.executor.as_ref().ok_or(FailureKind::PolicyBlocked)?;
        let action = resolver
            .resolve(&target)
            .map_err(|_| FailureKind::PolicyBlocked)?;
        if action.target != target {
            return Err(FailureKind::PolicyBlocked);
        }
        let sink = events.map(|sender| Arc::new(PluginRelay(sender)) as Arc<dyn PluginEventSink>);
        let result = executor
            .execute_with_events(&target, request, sink)
            .await
            .map_err(|_| FailureKind::AdapterFailure)?;
        if auth::contains_finalization_token(&result.output) {
            return Err(FailureKind::PolicyBlocked);
        }
        Ok(result)
    }
}

impl WorkerExecutor {
    /// Execute a placed plugin within a pinned workspace, rejecting unsupported jobs.
    pub async fn execute_job(
        &self,
        workspace_root: &Root,
        job: &crate::model::JobRequest,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Result<crate::model::JobResult, FailureKind> {
        self.execute_job_with_events(workspace_root, job, cancel, None)
            .await
    }

    /// Execute a job and relay events emitted by the operator's node adapter.
    pub async fn execute_job_with_events(
        &self,
        workspace_root: &Root,
        job: &crate::model::JobRequest,
        cancel: tokio_util::sync::CancellationToken,
        events: Option<WorkerEventSender>,
    ) -> Result<crate::model::JobResult, FailureKind> {
        use crate::model::{JobOutcome, JobRequest, JobResult, ReturnedArtifact};
        use noko_workflow::{model::NodeKind, placement::validate_placement};
        use ring::digest::{SHA256, digest};

        let JobRequest::Typed(node) = job else {
            let JobRequest::Raw(raw) = job else {
                unreachable!()
            };
            let is_plugin = raw.get("pluginId").is_some()
                || raw.get("kind").and_then(serde_json::Value::as_str) == Some("plugin");
            let output = if is_plugin {
                let direct: direct::RawPlugin =
                    serde_json::from_value(raw.clone()).map_err(|_| FailureKind::PolicyBlocked)?;
                if direct.kind.as_deref().is_some_and(|kind| kind != "plugin") {
                    return Err(FailureKind::PolicyBlocked);
                }
                workspace_root
                    .open_dir(&direct.workspace)
                    .map_err(|_| FailureKind::PolicyBlocked)?;
                let target = direct.preflight_plugin_target.map(Into::into);
                let claims = PluginClaims {
                    plugin_id: &direct.plugin_id,
                    preflight_target: target.as_ref(),
                    version: direct.version.as_deref(),
                    integrity_digest: direct.integrity_digest.as_deref(),
                    placed_workflow: false,
                };
                let request = PluginExecutionRequest {
                    operation_id: direct.operation_id,
                    input: direct.input,
                    attachments: Vec::new(),
                    cancel,
                };
                self.execute_plugin_with_events(&claims, &request, events)
                    .await?
                    .output
            } else {
                self.node_executor
                    .as_ref()
                    .ok_or(FailureKind::PolicyBlocked)?
                    .execute_raw_with_events(workspace_root, raw, cancel, events)
                    .await
                    .map_err(|_| FailureKind::AdapterFailure)?
                    .output
            };
            return Ok(JobResult {
                outcome: JobOutcome::Succeeded,
                output,
                artifacts: Vec::new(),
                error: None,
            });
        };
        let mut placement = node.placement.clone();
        placement.exports.clone_from(&node.exports);
        validate_placement(&placement).map_err(|_| FailureKind::PolicyBlocked)?;
        let workspace = workspace_root
            .open_dir(&placement.workspace)
            .map_err(|_| FailureKind::PolicyBlocked)?;
        let output = if let NodeKind::Plugin(plugin) = &node.node_kind {
            let plugin_id = node.plugin_id.as_ref().ok_or(FailureKind::PolicyBlocked)?;
            if plugin.plugin_id != *plugin_id {
                return Err(FailureKind::PolicyBlocked);
            }
            let claims = PluginClaims {
                plugin_id: plugin_id.as_str(),
                preflight_target: node.preflight_plugin_target.as_ref(),
                version: node.version.as_deref(),
                integrity_digest: node.integrity_digest.as_deref(),
                placed_workflow: true,
            };
            let request = PluginExecutionRequest {
                operation_id: node.execution_key.clone(),
                input: node.input.clone(),
                attachments: Vec::new(),
                cancel,
            };
            self.execute_plugin_with_events(&claims, &request, events)
                .await?
                .output
        } else {
            if node.plugin_id.is_some()
                || node.preflight_plugin_target.is_some()
                || node.version.is_some()
                || node.integrity_digest.is_some()
            {
                return Err(FailureKind::PolicyBlocked);
            }
            self.node_executor
                .as_ref()
                .ok_or(FailureKind::PolicyBlocked)?
                .execute_node_with_events(&workspace, node, cancel, events)
                .await
                .map_err(|_| FailureKind::AdapterFailure)?
                .output
        };
        let mut artifacts = Vec::with_capacity(node.exports.len());
        let mut remaining = 512 * 1024u64;
        for path in &node.exports {
            let bytes = workspace
                .read_file(path, remaining)
                .map_err(|_| FailureKind::PolicyBlocked)?;
            remaining = remaining.saturating_sub(bytes.len() as u64);
            let digest = digest(&SHA256, &bytes)
                .as_ref()
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect();
            artifacts.push(ReturnedArtifact {
                path: path.clone(),
                bytes,
                digest,
            });
        }
        Ok(JobResult {
            outcome: JobOutcome::Succeeded,
            output,
            artifacts,
            error: None,
        })
    }
}
