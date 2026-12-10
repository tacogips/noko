//! Dispatch plugins using the exact preflight-authorized identity.

use noko_session::{
    Attachment, AttachmentProjector, NodeOutcome, PluginAuthoredContext, PluginDispatchContext,
    PluginExecutionRequest, PluginExecutor, PluginResolver,
};
use noko_workflow::validate::ValidatedStep;
use ring::digest::{Context, SHA256};
use serde_json::Value;
use tokio_util::sync::CancellationToken;

/// Plugin dispatch rejected an unavailable or untrusted target.
#[derive(Debug, thiserror::Error)]
pub enum PluginDispatchError {
    #[error("plugin target is not authorized")]
    MissingTarget,
    #[error("plugin executor is unavailable")]
    MissingExecutor,
    #[error("plugin resolution failed: {0}")]
    Resolution(String),
    #[error("plugin resolver returned a different target")]
    TargetMismatch,
    #[error("attachment projection failed: {0}")]
    Projection(String),
    #[error("git finalization requires runner-owned execution identity")]
    MissingExecutionIdentity,
    #[error("plugin execution failed: {0}")]
    Execution(String),
}

/// Create a deterministic operation ID from unambiguously framed components.
#[must_use]
pub fn operation_id(session_id: &str, execution_id: &str) -> String {
    let mut digest = Context::new(&SHA256);
    for value in [session_id, execution_id] {
        digest.update(&(value.len() as u64).to_be_bytes());
        digest.update(value.as_bytes());
    }
    let digest = digest.finish();
    let mut result = String::with_capacity(64);
    for byte in digest.as_ref() {
        use std::fmt::Write;
        let _ = write!(result, "{byte:02x}");
    }
    result
}

fn receives_workflow_ops_identity(target: &noko_workflow::plugin::AuthorizedPluginTarget) -> bool {
    matches!(target, noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn { canonical_id } if matches!(canonical_id.as_str(), "noko/improve-workflow-context" | "noko/improve-workflow-apply" | "noko/workflow-create-register-run" | "noko/private-workflow"))
}

/// Inputs for executing a preflight-authorized plugin.
pub struct PluginDispatch<'a> {
    pub step: &'a ValidatedStep,
    pub resolver: Option<&'a dyn PluginResolver>,
    pub executor: Option<&'a dyn PluginExecutor>,
    pub projector: &'a (dyn AttachmentProjector + Sync),
    pub attachments: &'a [Attachment],
    pub session_id: &'a str,
    pub execution_id: &'a str,
    pub fanout_join: Option<noko_session::PluginFanoutJoinContext<'a>>,
    pub input: Value,
    pub cancel: CancellationToken,
}

/// Project attachments and pass the unchanged authorized target to the executor.
pub async fn execute_plugin(
    request: PluginDispatch<'_>,
) -> Result<NodeOutcome, PluginDispatchError> {
    execute_plugin_configured(request, PluginAuthoredContext::default()).await
}

pub(super) async fn execute_plugin_configured(
    request: PluginDispatch<'_>,
    authored: PluginAuthoredContext<'_>,
) -> Result<NodeOutcome, PluginDispatchError> {
    execute_plugin_inner(request, authored, None, None).await
}

pub(super) async fn execute_plugin_for_workflow<'a>(
    request: PluginDispatch<'a>,
    authored: PluginAuthoredContext<'a>,
    workflow_id: &'a noko_workflow::model::WorkflowId,
    identity: Option<&'a noko_session::PluginExecutionIdentity>,
) -> Result<NodeOutcome, PluginDispatchError> {
    execute_plugin_inner(request, authored, Some(workflow_id), identity).await
}

async fn execute_plugin_inner<'a>(
    request: PluginDispatch<'a>,
    authored: PluginAuthoredContext<'a>,
    workflow_id: Option<&'a noko_workflow::model::WorkflowId>,
    identity: Option<&'a noko_session::PluginExecutionIdentity>,
) -> Result<NodeOutcome, PluginDispatchError> {
    let target = request
        .step
        .plugin_target
        .as_ref()
        .ok_or(PluginDispatchError::MissingTarget)?;
    let git_route = matches!(target, noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn { canonical_id } if matches!(canonical_id.as_str(), "noko/git-commit" | "noko/git-push" | "noko/git-publish-branch"));
    let workflow_ops_route = receives_workflow_ops_identity(target);
    if git_route && identity.is_none() {
        return Err(PluginDispatchError::MissingExecutionIdentity);
    }
    let executor = request
        .executor
        .ok_or(PluginDispatchError::MissingExecutor)?;
    if let Some(resolver) = request.resolver {
        let action = resolver
            .resolve(target)
            .map_err(|err| PluginDispatchError::Resolution(err.to_string()))?;
        if &action.target != target {
            return Err(PluginDispatchError::TargetMismatch);
        }
    }
    let attachments = request
        .attachments
        .iter()
        .map(|item| {
            request
                .projector
                .project_for_target(target, item)
                .map_err(|err| PluginDispatchError::Projection(err.to_string()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let execution = PluginExecutionRequest {
        operation_id: operation_id(request.session_id, request.execution_id),
        input: request.input,
        attachments,
        cancel: request.cancel,
    };
    let result = if let Some(workflow_id) = workflow_id {
        executor
            .execute_for_step(
                target,
                &execution,
                authored,
                PluginDispatchContext {
                    workflow_id,
                    step_id: &request.step.step.id,
                    execution_identity: if git_route || workflow_ops_route {
                        identity
                    } else {
                        None
                    },
                    fanout_join: request.fanout_join,
                },
            )
            .await
    } else {
        executor
            .execute_authored(target, &execution, authored)
            .await
    };
    result.map_err(|err| PluginDispatchError::Execution(err.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    struct Observer(
        Mutex<
            Vec<(
                Option<noko_session::PluginExecutionIdentity>,
                String,
                String,
            )>,
        >,
    );
    impl noko_session::PluginExecutor for Observer {
        fn execute<'a>(
            &'a self,
            _: &'a noko_workflow::plugin::AuthorizedPluginTarget,
            _: &'a PluginExecutionRequest,
        ) -> noko_session::AdapterFuture<'a, NodeOutcome> {
            unreachable!()
        }
        fn execute_for_step<'a>(
            &'a self,
            _: &'a noko_workflow::plugin::AuthorizedPluginTarget,
            request: &'a PluginExecutionRequest,
            authored: PluginAuthoredContext<'a>,
            context: PluginDispatchContext<'a>,
        ) -> noko_session::AdapterFuture<'a, NodeOutcome> {
            self.0.lock().unwrap().push((
                context.execution_identity.cloned(),
                authored.version.unwrap_or_default().to_owned(),
                request.operation_id.clone(),
            ));
            Box::pin(async {
                Ok(NodeOutcome {
                    output: Value::Null,
                })
            })
        }
    }
    struct Projector;
    impl AttachmentProjector for Projector {
        fn project(
            &self,
            _: &Attachment,
        ) -> Result<noko_session::ProjectedAttachment, noko_session::ProjectionError> {
            unreachable!()
        }
    }
    #[test]
    fn operation_ids_are_stable_and_unambiguously_framed() {
        assert_eq!(operation_id("ab", "c"), operation_id("ab", "c"));
        assert_ne!(operation_id("ab", "c"), operation_id("a", "bc"));
        assert_eq!(operation_id("s", "e").len(), 64);
    }
    #[tokio::test]
    async fn dispatch_forwards_only_authenticated_identity_to_exact_workflow_ops_routes() {
        use noko_workflow::plugin::AuthorizedPluginTarget;

        let observer = Observer(Mutex::new(Vec::new()));
        let workflow = noko_workflow::model::WorkflowId::new("workflow").unwrap();
        let identity = noko_session::PluginExecutionIdentity {
            workflow_execution_id: noko_session::SessionId::new("session").unwrap(),
            step_execution_id: noko_session::ExecutionId::new("execution").unwrap(),
            attempt: std::num::NonZeroU32::MIN,
            predecessors: vec![],
        };
        let builtin = |id| AuthorizedPluginTarget::BuiltIn {
            canonical_id: noko_workflow::model::PluginId::new(id).unwrap(),
        };
        let targets = [
            builtin("noko/improve-workflow-context"),
            builtin("noko/improve-workflow-apply"),
            builtin("noko/workflow-create-register-run"),
            builtin("noko/private-workflow"),
            builtin("noko/array-gather"),
            builtin("noko/improve-workflow-apply-extra"),
            AuthorizedPluginTarget::ManifestAction {
                package_id: "noko".into(),
                action_name: "improve-workflow-apply".into(),
                version: "1".into(),
                integrity_digest: "digest".into(),
            },
        ];
        for (index, target) in targets.into_iter().enumerate() {
            let step = ValidatedStep {
                step: serde_json::from_value(serde_json::json!({"id":"step","nodeId":"node"}))
                    .unwrap(),
                plugin_target: Some(target),
                agent_model: None,
            };
            for authority in [Some(&identity), None] {
                execute_plugin_for_workflow(
                    PluginDispatch {
                        step: &step,
                        resolver: None,
                        executor: Some(&observer),
                        projector: &Projector,
                        attachments: &[],
                        session_id: "session",
                        execution_id: "execution",
                        fanout_join: None,
                        input: Value::Null,
                        cancel: CancellationToken::new(),
                    },
                    PluginAuthoredContext {
                        version: Some("1"),
                        config: None,
                    },
                    &workflow,
                    authority,
                )
                .await
                .unwrap();
                let observed = observer.0.lock().unwrap();
                let (actual_identity, version, operation) = observed.last().unwrap();
                assert_eq!(
                    actual_identity.as_ref(),
                    if index < 4 { authority } else { None }
                );
                assert_eq!(version, "1");
                assert_eq!(operation, &operation_id("session", "execution"));
            }
        }
    }
}
