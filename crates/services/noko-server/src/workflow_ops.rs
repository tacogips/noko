//! Host-provisioned authority and fail-closed workflow-operation dispatch.
#[allow(dead_code)]
mod apply_authority;
#[allow(dead_code)]
mod apply_dispatch;
mod apply_provision;
mod child_timeout;
mod context_authority;
#[allow(dead_code)]
mod create_register_run;
#[allow(dead_code)]
mod digest;
mod grant;
mod local_apply;
pub use local_apply::{
    LocalApplyError, LocalApplyMode, LocalApplyOutcome, LocalApplyRequest, apply_local,
    local_apply_plugins,
};
#[allow(dead_code)]
mod improve_apply;
#[allow(dead_code)]
mod improve_context;
#[allow(dead_code)]
mod nested;
#[allow(dead_code)]
mod private_workflow;
pub use apply_provision::ApplyHostResources;
pub(crate) use apply_provision::{ApplyPortContext, provision as apply_port};
pub use create_register_run::CreateHostResources;
pub(crate) use create_register_run::{CreatePortContext, create_port};
pub use grant::{CreatePolicy, PinnedWorkflow, PrivateBackend, PrivatePolicy, WorkflowOpsGrant};
pub use private_workflow::PrivateHostResources;
pub use private_workflow::worker as private_worker;

use noko_adapter::workflow_plugin::BuiltinWorkflow;
use noko_plugin::invocation::ScopeSet;
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginDispatchContext,
    PluginExecutionRequest,
};
use noko_workflow::{model::WorkflowId, plugin::AuthorizedPluginTarget};
use std::sync::Arc;

fn is_workflow_op(id: &str) -> bool {
    matches!(
        id,
        "noko/private-workflow"
            | "noko/workflow-create-register-run"
            | "noko/improve-workflow-context"
            | "noko/improve-workflow-apply"
    )
}
fn unauthorized() -> AdapterError {
    AdapterError("workflow operation unauthorized".into())
}

/// Per-launch host boundary. Operation implementations are intentionally disabled.
pub(crate) struct WorkflowOpsExecutor {
    pub fallback: Arc<dyn BuiltinWorkflow>,
    pub grant: Option<WorkflowOpsGrant>,
    pub ceiling: ScopeSet,
    pub owner: Option<String>,
    pub origin: Option<String>,
    pub catalog: Option<Arc<noko_registry::catalog::Catalog>>,
    pub store: Option<Arc<noko_store_sqlite::SqliteStore>>,
    pub create_port: Option<Arc<dyn create_register_run::HostPort>>,
    pub apply_port: Option<Arc<ApplyHostResources>>,
}
impl WorkflowOpsExecutor {
    fn authorized(
        &self,
        id: &str,
        request: &PluginExecutionRequest,
        workflow: &WorkflowId,
        identity_present: bool,
    ) -> bool {
        self.grant.as_ref().is_some_and(|g| {
            !request.cancel.is_cancelled()
                && identity_present
                && self.owner.as_deref() == Some(g.owner.as_str())
                && &g.workflow_id == workflow
                && self.ceiling.contains(id)
                && g.allowed.contains(id)
                && g.pinned
                    .as_ref()
                    .is_none_or(|p| self.origin.as_deref() == Some(p.origin_id.as_str()))
        })
    }
    fn disabled<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        workflow: &'a WorkflowId,
        identity_present: bool,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if !self.authorized(id, request, workflow, identity_present) {
                return Err(unauthorized());
            }
            Err(AdapterError("workflow operation unavailable".into()))
        })
    }
}
impl BuiltinWorkflow for WorkflowOpsExecutor {
    fn supports_step_timeout(&self, id: &WorkflowId, target: &AuthorizedPluginTarget) -> bool {
        self.fallback.supports_step_timeout(id, target)
    }
    fn step_teardown_verified(&self, id: &WorkflowId, target: &AuthorizedPluginTarget) -> bool {
        self.fallback.step_teardown_verified(id, target)
    }
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if is_workflow_op(id) {
            Box::pin(async { Err(unauthorized()) })
        } else {
            self.fallback.execute(id, request)
        }
    }
    fn execute_configured<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        config: Option<&'a serde_json::Map<String, serde_json::Value>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if is_workflow_op(id) {
            Box::pin(async { Err(unauthorized()) })
        } else {
            self.fallback.execute_configured(id, request, config)
        }
    }
    fn execute_authored<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if is_workflow_op(id) {
            Box::pin(async { Err(unauthorized()) })
        } else {
            self.fallback.execute_authored(id, request, authored)
        }
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if is_workflow_op(id) {
            self.disabled(id, request, workflow, false)
        } else {
            self.fallback
                .execute_for_workflow(id, request, authored, workflow)
        }
    }
    fn execute_for_step<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if is_workflow_op(id) {
            if id == "noko/private-workflow"
                && self.authorized(
                    id,
                    request,
                    context.workflow_id,
                    context.execution_identity.is_some(),
                )
            {
                return Box::pin(async move {
                    private_workflow::dispatch(self, request, authored, context).await
                });
            }
            if id == "noko/improve-workflow-apply"
                && self.authorized(
                    id,
                    request,
                    context.workflow_id,
                    context.execution_identity.is_some(),
                )
            {
                return Box::pin(async move {
                    match &self.apply_port {
                        Some(resources) => {
                            apply_dispatch::execute(self, &resources.port(), request, context)
                        }
                        None => apply_dispatch::replay(self, request, context),
                    }
                });
            }
            if id == "noko/workflow-create-register-run"
                && self.authorized(
                    id,
                    request,
                    context.workflow_id,
                    context.execution_identity.is_some(),
                )
            {
                return Box::pin(async move {
                    create_register_run::dispatch(self, request, context).await
                });
            }
            if id == "noko/improve-workflow-context"
                && self.authorized(
                    id,
                    request,
                    context.workflow_id,
                    context.execution_identity.is_some(),
                )
            {
                return Box::pin(async move {
                    context_authority::execute(self, request, authored, context)
                });
            }
            self.disabled(
                id,
                request,
                context.workflow_id,
                context.execution_identity.is_some(),
            )
        } else {
            self.fallback
                .execute_for_step(id, request, authored, context)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_session::{NodeOutcome, PluginExecutionRequest};
    use std::collections::BTreeSet;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Fallback(Arc<AtomicUsize>);
    impl BuiltinWorkflow for Fallback {
        fn execute<'a>(
            &'a self,
            _: &'a str,
            _: &'a PluginExecutionRequest,
        ) -> AdapterFuture<'a, NodeOutcome> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Box::pin(async {
                Ok(NodeOutcome {
                    output: serde_json::Value::Null,
                })
            })
        }
    }
    #[tokio::test]
    async fn grant_ceiling_identity_and_cancellation_fail_closed() {
        let id = "noko/improve-workflow-context";
        let workflow = WorkflowId::new("example").unwrap();
        let grant = WorkflowOpsGrant {
            owner: "owner".into(),
            workflow_id: workflow.clone(),
            pinned: Some(PinnedWorkflow {
                origin_id: "origin".into(),
                mutable_registry_digest: "digest".into(),
                definition_revision: "revision".into(),
            }),
            allowed: BTreeSet::from([id.into()]),
            create: None,
            private: None,
            nested_depth_remaining: 1,
        };
        let calls = Arc::new(AtomicUsize::new(0));
        let mut executor = WorkflowOpsExecutor {
            fallback: Arc::new(Fallback(calls.clone())),
            grant: None,
            ceiling: ScopeSet::new([id]).unwrap(),
            owner: Some("owner".into()),
            origin: Some("origin".into()),
            catalog: None,
            store: None,
            create_port: None,
            apply_port: None,
        };
        let request = PluginExecutionRequest {
            operation_id: "operation".into(),
            input: serde_json::Value::Null,
            attachments: vec![],
            cancel: tokio_util::sync::CancellationToken::new(),
        };
        assert!(!executor.authorized(id, &request, &workflow, true));
        executor.grant = Some(grant.clone());
        assert!(executor.authorized(id, &request, &workflow, true));
        assert!(!executor.authorized(id, &request, &workflow, false));
        assert!(!executor.authorized(id, &request, &WorkflowId::new("other").unwrap(), true));
        executor.owner = Some("other".into());
        assert!(!executor.authorized(id, &request, &workflow, true));
        executor.owner = Some("owner".into());
        executor.origin = Some("other".into());
        assert!(!executor.authorized(id, &request, &workflow, true));
        executor.origin = Some("origin".into());
        executor.ceiling = ScopeSet::default();
        assert!(!executor.authorized(id, &request, &workflow, true));
        executor.ceiling = ScopeSet::new([id]).unwrap();
        let child = grant.child(workflow.clone()).unwrap();
        assert_eq!(child.nested_depth_remaining, 0);
        assert!(child.child(workflow.clone()).is_none());
        executor.grant = Some(child);
        assert!(!executor.authorized(id, &request, &workflow, true));
        executor.grant = Some(grant);
        request.cancel.cancel();
        assert!(!executor.authorized(id, &request, &workflow, true));
        assert!(
            executor
                .execute_for_workflow(id, &request, PluginAuthoredContext::default(), &workflow)
                .await
                .is_err()
        );
        let step = noko_workflow::model::StepId::new("step").unwrap();
        let identity = noko_session::PluginExecutionIdentity {
            workflow_execution_id: noko_session::SessionId::new("session").unwrap(),
            step_execution_id: noko_session::ExecutionId::new("execution").unwrap(),
            attempt: std::num::NonZeroU32::new(1).unwrap(),
            predecessors: vec![],
        };
        let context = PluginDispatchContext {
            workflow_id: &workflow,
            step_id: &step,
            execution_identity: Some(&identity),
            fanout_join: None,
        };
        let fresh = PluginExecutionRequest {
            operation_id: "fresh".into(),
            input: serde_json::Value::Null,
            attachments: vec![],
            cancel: tokio_util::sync::CancellationToken::new(),
        };
        executor.grant = None;
        assert_eq!(
            executor
                .execute_for_step(id, &fresh, PluginAuthoredContext::default(), context)
                .await
                .unwrap_err()
                .0,
            "workflow operation unauthorized"
        );
        executor.grant = Some(WorkflowOpsGrant {
            owner: "owner".into(),
            workflow_id: workflow.clone(),
            pinned: None,
            allowed: BTreeSet::from([id.into()]),
            create: None,
            private: None,
            nested_depth_remaining: 0,
        });
        executor.ceiling = ScopeSet::default();
        assert_eq!(
            executor
                .execute_for_step(id, &fresh, PluginAuthoredContext::default(), context)
                .await
                .unwrap_err()
                .0,
            "workflow operation unauthorized"
        );
        executor.ceiling = ScopeSet::new([id, "noko/private-workflow"]).unwrap();
        assert_eq!(
            executor
                .execute_for_step(
                    "noko/private-workflow",
                    &fresh,
                    PluginAuthoredContext::default(),
                    context
                )
                .await
                .unwrap_err()
                .0,
            "workflow operation unauthorized"
        );
        assert_eq!(
            executor
                .execute_for_step(id, &fresh, PluginAuthoredContext::default(), context)
                .await
                .unwrap_err()
                .0,
            "workflow operation unauthorized"
        );
        assert_eq!(calls.load(Ordering::SeqCst), 0);
    }
}
