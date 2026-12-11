//! Workflow-bound decision provider dispatch.
use super::typesafe_binding::TypeSafeGrant;
use noko_adapter::workflow_plugin::BuiltinWorkflow;
use noko_ai_agents::driver::httpturn::StreamingHttpTransport;
use noko_session::AdapterError;
use noko_workflow::model::WorkflowId;
use std::sync::Arc;

fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized decision request".into())
}

/// A workflow-bound host decorator. Absence of a grant rejects the family.
pub struct DecisionHost {
    pub workflow_id: WorkflowId,
    pub typesafe: Option<TypeSafeGrant>,
    pub openrouter: Option<super::openrouter_decisions_binding::OpenRouterDecisionsGrant>,
    pub clock: Arc<dyn noko_clock::Clock>,
    pub transport: Arc<dyn StreamingHttpTransport>,
    pub fallback: Arc<dyn BuiltinWorkflow>,
}

impl BuiltinWorkflow for DecisionHost {
    fn supports_step_timeout(
        &self,
        workflow_id: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        self.fallback.supports_step_timeout(workflow_id, target)
    }
    fn step_teardown_verified(
        &self,
        workflow_id: &WorkflowId,
        target: &noko_workflow::plugin::AuthorizedPluginTarget,
    ) -> bool {
        self.fallback.step_teardown_verified(workflow_id, target)
    }
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a noko_session::PluginExecutionRequest,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        if id != "noko/typesafe-decision" {
            return self.fallback.execute(id, request);
        }
        Box::pin(async { Err(invalid()) })
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a noko_session::PluginExecutionRequest,
        authored: noko_session::PluginAuthoredContext<'a>,
        workflow_id: &'a WorkflowId,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        if id != "noko/typesafe-decision" {
            return self
                .fallback
                .execute_for_workflow(id, request, authored, workflow_id);
        }
        Box::pin(async move {
            if workflow_id != &self.workflow_id
                || request.cancel.is_cancelled()
                || !request.attachments.is_empty()
                || authored.version.is_some_and(|v| v != "1")
            {
                return Err(invalid());
            }
            let mut config = noko_adapter::workflow_plugin::data::render_config(
                id,
                authored.config.ok_or_else(invalid)?,
                &request.input,
            )
            .map_err(|_| invalid())?;
            let configured_services =
                usize::from(self.typesafe.is_some()) + usize::from(self.openrouter.is_some());
            if config.get("decisionProvider").is_none() && configured_services != 1 {
                return Err(AdapterError(
                    "decision provider selection is ambiguous or unavailable".into(),
                ));
            }
            let provider = match config.get("decisionProvider") {
                Some(serde_json::Value::String(provider)) => provider.clone(),
                None => match (&self.typesafe, &self.openrouter) {
                    (Some(_), None) => "typesafe".to_owned(),
                    (None, Some(_)) => "openrouter".to_owned(),
                    _ => return Err(invalid()),
                },
                _ => return Err(invalid()),
            };
            config.insert("decisionProvider".into(), provider.clone().into());
            noko_plugin::catalog::validate_decision_input(
                &serde_json::Value::Object(config.clone()),
                configured_services,
            )
            .map_err(|_| invalid())?;
            config.remove("decisionProvider");
            let output = match provider.as_str() {
                "typesafe" => {
                    // The native TypeSafe endpoint only supports decisions and does
                    // not accept OpenRouter routing preferences.
                    if config
                        .remove("route")
                        .is_some_and(|route| route != "decisions")
                        || config.contains_key("provider")
                    {
                        return Err(invalid());
                    }
                    self.typesafe
                        .as_ref()
                        .ok_or_else(invalid)?
                        .evaluate(
                            serde_json::Value::Object(config),
                            self.transport.as_ref(),
                            &request.cancel,
                        )
                        .await?
                }
                "openrouter" => {
                    self.openrouter
                        .as_ref()
                        .ok_or_else(invalid)?
                        .evaluate_with_host(
                            serde_json::Value::Object(config),
                            self.transport.as_ref(),
                            self.clock.as_ref(),
                            &request.cancel,
                        )
                        .await?
                }
                _ => return Err(invalid()),
            };
            Ok(noko_session::NodeOutcome { output })
        })
    }
    fn execute_for_step<'a>(
        &'a self,
        id: &'a str,
        request: &'a noko_session::PluginExecutionRequest,
        authored: noko_session::PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        if id != "noko/typesafe-decision" {
            return self
                .fallback
                .execute_for_step(id, request, authored, context);
        }
        self.execute_for_workflow(id, request, authored, context.workflow_id)
    }
}
