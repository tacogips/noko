//! Host-provisioned TypeSafe decision authority.
use noko_adapter::workflow_plugin::BuiltinWorkflow;
use noko_ai_agents::{
    core::SecretString,
    driver::httpturn::StreamingHttpTransport,
    utilities::typesafe::{self, Question},
};
use noko_session::AdapterError;
use noko_workflow::model::WorkflowId;
use serde::Deserialize;
use std::sync::Arc;
use std::{
    collections::{BTreeMap, BTreeSet},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

/// Policy assigned by a trusted composition root, never by workflow input.
#[derive(Clone, Debug)]
pub struct TypeSafeGrant {
    pub credential: SecretString,
    pub base_url: String,
    pub question_kinds: BTreeSet<String>,
    pub max_items: usize,
    pub timeout: Duration,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Input {
    model: String,
    state: serde_json::Value,
    questions: BTreeMap<String, Question>,
}

fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized TypeSafe request".into())
}

impl TypeSafeGrant {
    /// Evaluates an authored request under the host's policy and endpoint.
    pub async fn evaluate(
        &self,
        input: serde_json::Value,
        transport: &dyn StreamingHttpTransport,
        cancel: &CancellationToken,
    ) -> Result<serde_json::Value, AdapterError> {
        let input: Input = serde_json::from_value(input).map_err(|_| invalid())?;
        if self.credential.expose_secret().trim().is_empty()
            || self.timeout.is_zero()
            || self.max_items == 0
            || input.questions.is_empty()
            || input.questions.len() > self.max_items
            || input.questions.values().any(|q| {
                let kind = match q {
                    Question::Choice { .. } => "Choice",
                    Question::Score { .. } => "Score",
                    Question::Noul { .. } => "Noul",
                    Question::Box { .. } => "Box",
                };
                !self.question_kinds.contains(kind)
            })
        {
            return Err(invalid());
        }
        let req = typesafe::Request {
            model: input.model,
            state: input.state,
            questions: input.questions,
            assets: BTreeMap::new(),
            env: BTreeMap::from([(
                "TYPESAFE_API_KEY".into(),
                self.credential.expose_secret().to_owned(),
            )]),
            api_key_env: None,
            base_url: Some(self.base_url.clone()),
        };
        let output = tokio::time::timeout(self.timeout, typesafe::evaluate(req, transport, cancel))
            .await
            .map_err(|_| invalid())?
            .map_err(|_| invalid())?;
        serde_json::to_value(output).map_err(|_| invalid())
    }
}

/// A workflow-bound host decorator. Absence of a grant rejects the family.
pub struct TypeSafeHost {
    pub workflow_id: WorkflowId,
    pub grant: Option<TypeSafeGrant>,
    pub transport: Arc<dyn StreamingHttpTransport>,
    pub fallback: Arc<dyn BuiltinWorkflow>,
}

impl BuiltinWorkflow for TypeSafeHost {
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
            let grant = self.grant.as_ref().ok_or_else(invalid)?;
            let config = noko_adapter::workflow_plugin::data::render_config(
                id,
                authored.config.ok_or_else(invalid)?,
                &request.input,
            )
            .map_err(|_| invalid())?;
            let output = grant
                .evaluate(
                    serde_json::Value::Object(config),
                    self.transport.as_ref(),
                    &request.cancel,
                )
                .await?;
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
