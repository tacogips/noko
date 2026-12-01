use super::super::BuiltinWorkflow;
use super::{canonical, invalid, receipt, render_config};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::Value;
use std::sync::Arc;

/// Supplies joins published by the trusted runner for a workflow invocation.
pub trait FanoutJoinSource: Send + Sync {
    /// Retrieve the runner-owned terminal join for this invocation and group.
    fn join(
        &self,
        workflow_id: &WorkflowId,
        request: &PluginExecutionRequest,
        group_id: &str,
    ) -> Result<Value, AdapterError>;
}

/// Fails closed when runner-owned join delivery is unavailable.
pub struct UnavailableJoins;
impl FanoutJoinSource for UnavailableJoins {
    fn join(
        &self,
        _: &WorkflowId,
        _: &PluginExecutionRequest,
        _: &str,
    ) -> Result<Value, AdapterError> {
        Err(AdapterError("runner fanout join unavailable".into()))
    }
}

/// Production wrapper binding a runner-selected delivery to the durable join.
pub struct OwnedGatherHost {
    pub workflow_id: WorkflowId,
    pub store: Arc<noko_store_sqlite::SqliteStore>,
    pub fallback: Arc<dyn BuiltinWorkflow>,
}

struct PinnedJoin(Value);
impl FanoutJoinSource for PinnedJoin {
    fn join(
        &self,
        _: &WorkflowId,
        _: &PluginExecutionRequest,
        group: &str,
    ) -> Result<Value, AdapterError> {
        if self.0.get("groupId").and_then(Value::as_str) != Some(group) {
            return Err(invalid());
        }
        Ok(self.0.clone())
    }
}
impl BuiltinWorkflow for OwnedGatherHost {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.fallback.execute(id, request)
    }
    fn supports_step_timeout(
        &self,
        workflow: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        self.fallback.supports_step_timeout(workflow, target)
    }
    fn step_teardown_verified(
        &self,
        workflow: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        self.fallback.step_teardown_verified(workflow, target)
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.fallback
            .execute_for_workflow(id, request, authored, workflow)
    }
    fn execute_for_step<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if id != "noko/array-gather" {
                return self
                    .fallback
                    .execute_for_step(id, request, authored, context)
                    .await;
            }
            if context.workflow_id != &self.workflow_id {
                return Err(invalid());
            }
            let provenance = context.fanout_join.ok_or_else(invalid)?;
            let value = self
                .store
                .read_local_fanout_join(
                    context.workflow_id,
                    provenance.parent_session_id,
                    provenance.source_execution_id,
                    provenance.group_id,
                    context.step_id,
                )
                .map_err(|_| invalid())?
                .ok_or_else(invalid)?;
            let source = PinnedJoin(value);
            GatherBuiltinWorkflow {
                joins: &source,
                fallback: self.fallback.as_ref(),
            }
            .execute_for_workflow(id, request, authored, context.workflow_id)
            .await
        })
    }
}

/// Executes array-gather using a host-owned source of fanout provenance.
pub struct GatherBuiltinWorkflow<'a> {
    /// Trusted runtime source; authored input must never implement this authority.
    pub joins: &'a dyn FanoutJoinSource,
    /// Delegate for other operations.
    pub fallback: &'a dyn BuiltinWorkflow,
}
impl BuiltinWorkflow for GatherBuiltinWorkflow<'_> {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id == "noko/array-gather" {
            Box::pin(async { Err(AdapterError("validated workflow identity required".into())) })
        } else {
            self.fallback.execute(id, request)
        }
    }
    fn execute_authored<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id == "noko/array-gather" {
            Box::pin(async { Err(AdapterError("validated workflow identity required".into())) })
        } else {
            self.fallback.execute_authored(id, request, authored)
        }
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id != "noko/array-gather" {
            return self
                .fallback
                .execute_for_workflow(id, request, authored, workflow_id);
        }
        Box::pin(async move {
            if request.cancel.is_cancelled() {
                return Err(AdapterError("plugin invocation cancelled".into()));
            }
            if authored.version.is_some_and(|v| v != "1") {
                return Err(invalid());
            }
            let config = render_config(id, authored.config.ok_or_else(invalid)?, &request.input)?;
            let group = config
                .get("groupId")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty() && s.len() <= 1024)
                .ok_or_else(invalid)?;
            let join = self.joins.join(workflow_id, request, group)?;
            if let Some(authored_join) = config.get("join")
                && canonical::bytes(authored_join)? != canonical::bytes(&join)?
            {
                return Err(invalid());
            }
            let output = receipt::gather(&config, &join, &|| request.cancel.is_cancelled())?;
            Ok(NodeOutcome { output })
        })
    }
}
