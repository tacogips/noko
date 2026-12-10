//! Isolated workflow execution and session-control GraphQL boundary.
pub use noko_retention::exec_lock::SessionExecutionLockRegistry;

mod principal;
use noko_adapter::workflow_plugin::AuthenticatedOwner;
pub use principal::ExecutionPrincipal;

mod builtin_dispatch;
pub use builtin_dispatch::{BuiltinDispatchFactory, BuiltinDispatchHost};

mod native_dispatch;
pub use native_dispatch::{NativeDispatchFactory, NativeHost, NativeInputs};

mod route_witness;
pub use route_witness::{CatalogGatherRouteWitness, DirectDriverRegistration};

mod terminal;
pub use terminal::{resume_refusal, terminal_status};

mod launch;
#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub use launch::formal_hooks;
mod read;
pub use launch::{
    ExecutionFactory, ExternalCalleePreflight, ExternalCalleePreflightFuture, LaunchControls,
    LaunchLineage, SqliteExecutionProvider, TrustedWorkflow, admit_callees,
};
pub use read::SqliteExecutionReader;

use std::sync::Arc;

use async_graphql::{
    Context, Enum, ErrorExtensions, InputObject, Object, SimpleObject, async_trait::async_trait,
};

use crate::{Scope, registry::WorkflowJsonObject};

/// Inbound event provided only through the host execution API, never GraphQL input.
#[derive(Clone, Debug)]
pub struct TrustedInboundEvent {
    pub origin: String,
    pub workflow_id: noko_workflow::model::WorkflowId,
    pub receipt: String,
    pub caller: String,
    pub tenant: String,
    pub scope: String,
    pub text: String,
    pub personas: Vec<TrustedInboundPersona>,
    /// Host-authenticated reply target and connector capability, never workflow input.
    pub reply: Option<TrustedInboundReply>,
}

/// Opaque destination and capability identified by the authenticated event provider.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct TrustedInboundReply {
    pub destination: String,
    pub capability: String,
}

/// Catalog-selected persona for an inbound event.
#[derive(Clone, Debug)]
pub struct TrustedInboundPersona {
    pub id: String,
    pub scope: String,
}

#[derive(Debug, Clone, Copy, Enum, Eq, PartialEq)]
pub enum StallStrategyInput {
    Nudge,
    Rerun,
}

#[derive(Clone, InputObject)]
pub struct StallRecoveryInput {
    pub enabled: Option<bool>,
    pub check_interval_seconds: Option<i32>,
    pub stall_threshold_seconds: Option<i32>,
    pub nudge_grace_seconds: Option<i32>,
    pub strategy: Option<StallStrategyInput>,
    pub nudge_prompt: Option<String>,
    pub max_nudges: Option<i32>,
    pub max_handover_restarts: Option<i32>,
    pub handover_prompt_template: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct ExecuteWorkflowInput {
    pub topic: Option<String>,
    pub workflow_name: String,
    pub runtime_variables: Option<WorkflowJsonObject>,
    pub instance_identity: Option<String>,
    pub node_patch: Option<WorkflowJsonObject>,
    pub max_steps: Option<i32>,
    pub max_concurrency: Option<i32>,
    pub max_loop_iterations: Option<i32>,
    pub disable_default_loop_guard: Option<bool>,
    pub default_timeout_ms: Option<i32>,
    pub bot_id: Option<String>,
    pub stall_recovery: Option<StallRecoveryInput>,
}

#[derive(Clone, Default, InputObject)]
pub struct ExecuteWorkflowOptionsInput {
    pub entry_step: Option<String>,
}

#[derive(Clone, Default, InputObject)]
pub struct RerunSessionOptionsInput {
    pub preserve_history: Option<bool>,
    pub max_steps: Option<i32>,
}

#[derive(Clone, InputObject)]
pub struct RerunSessionInput {
    pub workflow_id: String,
    pub session_id: String,
    pub step_id: String,
    pub manager_session_id: Option<String>,
}
#[derive(Clone, InputObject)]
pub struct ResumeSessionInput {
    pub workflow_id: String,
    pub session_id: String,
    pub manager_session_id: Option<String>,
}
#[derive(Clone, Default, InputObject)]
pub struct ResumeSessionOptionsInput {
    /// Execution ids of interrupted branch steps whose unknown effect the
    /// operator accepts; those steps run again.
    pub acknowledge_interrupted_executions: Option<Vec<String>>,
}
#[derive(Clone, InputObject)]
pub struct StopSessionInput {
    pub workflow_id: String,
    pub session_id: String,
    pub reason: Option<String>,
    pub manager_session_id: Option<String>,
}
#[derive(Clone, InputObject)]
pub struct ContinueSessionInput {
    pub workflow_id: String,
    pub session_id: String,
    pub input: WorkflowJsonObject,
}

#[derive(SimpleObject)]
pub struct ExecuteWorkflowPayload {
    pub workflow_execution_id: String,
    pub session_id: String,
    pub status: String,
    pub exit_code: i32,
}
#[derive(SimpleObject)]
pub struct WorkflowExecutionSummary {
    pub session: WorkflowExecutionSessionSummary,
    pub node_executions: Vec<WorkflowExecutionNodeSummary>,
}
#[derive(SimpleObject)]
pub struct WorkflowExecutionSessionSummary {
    pub session_id: String,
    pub workflow_name: String,
    pub workflow_id: String,
    pub transitions: Vec<WorkflowExecutionTransitionSummary>,
}
#[derive(SimpleObject)]
pub struct WorkflowExecutionTransitionSummary {
    pub when: Option<String>,
}
#[derive(SimpleObject)]
pub struct WorkflowExecutionNodeSummary {
    pub node_exec_id: String,
}
#[derive(SimpleObject)]
pub struct ControlPlaneResult {
    pub accepted: bool,
    pub status: String,
    pub diagnostics: Vec<String>,
}
#[derive(SimpleObject)]
pub struct SessionLineage {
    pub session_id: String,
    pub parent_session_id: Option<String>,
    pub root_session_id: String,
    pub entry_mode: String,
    pub source_step_id: Option<String>,
}
#[derive(SimpleObject)]
pub struct SessionMutationPayload {
    pub result: ControlPlaneResult,
    pub session_id: Option<String>,
    pub status: Option<String>,
    pub lineage: Option<SessionLineage>,
}

/// Non-sensitive, domain-specific rejection returned in GraphQL error extensions.
#[derive(Debug)]
pub struct ExecutionRejection {
    pub code: String,
    pub message: String,
}
impl ExecutionRejection {
    fn graphql(self) -> async_graphql::Error {
        async_graphql::Error::new(self.message).extend_with(|_, ext| ext.set("code", self.code))
    }
}

/// Host provider must enforce persisted ownership, workflow identity and admission.
#[async_trait]
pub trait ExecutionProvider: Send + Sync + 'static {
    /// Access the owner-scoped durable manager journal when supported.
    fn manager_store(&self) -> Option<Arc<noko_store_sqlite::session::SqliteStore>> {
        None
    }

    async fn workflow_execution(
        &self,
        principal: &ExecutionPrincipal,
        id: &str,
    ) -> Result<Option<WorkflowExecutionSummary>, ExecutionRejection>;
    async fn execute_workflow(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection>;
    async fn execute_workflow_with_options(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
        options: ExecuteWorkflowOptionsInput,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        if options.entry_step.is_some() {
            return Err(ExecutionRejection {
                code: "UNSUPPORTED_OVERRIDE".into(),
                message: "execution options are unsupported".into(),
            });
        }
        self.execute_workflow(principal, input).await
    }
    async fn rerun_session(
        &self,
        principal: &ExecutionPrincipal,
        input: RerunSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection>;
    async fn rerun_session_with_options(
        &self,
        principal: &ExecutionPrincipal,
        input: RerunSessionInput,
        options: RerunSessionOptionsInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        if options.preserve_history.is_some() || options.max_steps.is_some() {
            return Err(ExecutionRejection {
                code: "UNSUPPORTED_OVERRIDE".into(),
                message: "rerun options are unsupported".into(),
            });
        }
        self.rerun_session(principal, input).await
    }
    async fn resume_session(
        &self,
        principal: &ExecutionPrincipal,
        input: ResumeSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection>;
    async fn resume_session_with_options(
        &self,
        principal: &ExecutionPrincipal,
        input: ResumeSessionInput,
        options: ResumeSessionOptionsInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        if options
            .acknowledge_interrupted_executions
            .is_some_and(|ids| !ids.is_empty())
        {
            return Err(ExecutionRejection {
                code: "UNSUPPORTED_OVERRIDE".into(),
                message: "resume options are unsupported".into(),
            });
        }
        self.resume_session(principal, input).await
    }
    async fn stop_session(
        &self,
        principal: &ExecutionPrincipal,
        input: StopSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection>;
    async fn continue_session(
        &self,
        principal: &ExecutionPrincipal,
        input: ContinueSessionInput,
    ) -> Result<ControlPlaneResult, ExecutionRejection>;
}

fn principal<'a>(
    ctx: &'a Context<'_>,
    scope: Scope,
    local: bool,
) -> async_graphql::Result<&'a ExecutionPrincipal> {
    let principal = ctx.data::<ExecutionPrincipal>()?;
    if !principal.scope().allows(scope) || (local && !principal.locally_trusted()) {
        return Err(async_graphql::Error::new("scope_insufficient")
            .extend_with(|_, ext| ext.set("code", "scope_insufficient")));
    }
    Ok(principal)
}

pub(crate) async fn execute_workflow_checked(
    provider: &dyn ExecutionProvider,
    ctx: &Context<'_>,
    mut input: ExecuteWorkflowInput,
    options: Option<ExecuteWorkflowOptionsInput>,
) -> async_graphql::Result<ExecuteWorkflowPayload> {
    let principal = principal(ctx, Scope::Operate, false)?;
    if let Some(bot) = input.bot_id.as_mut() {
        *bot = bot.trim().to_owned();
        if bot.is_empty() {
            return Err(ExecutionRejection {
                code: "INVALID_EXECUTION".into(),
                message: "botId must not be blank".into(),
            }
            .graphql());
        }
    }
    provider
        .execute_workflow_with_options(principal, input, options.unwrap_or_default())
        .await
        .map_err(ExecutionRejection::graphql)
}

/// Query root for use in an isolated schema.
pub struct ExecutionQuery(pub Arc<dyn ExecutionProvider>);
#[Object]
impl ExecutionQuery {
    async fn workflow_execution(
        &self,
        ctx: &Context<'_>,
        workflow_execution_id: String,
    ) -> async_graphql::Result<Option<WorkflowExecutionSummary>> {
        self.0
            .workflow_execution(principal(ctx, Scope::Read, false)?, &workflow_execution_id)
            .await
            .map_err(ExecutionRejection::graphql)
    }
}

/// Mutation root for use in an isolated schema.
pub struct ExecutionMutation(pub Arc<dyn ExecutionProvider>);
#[Object]
impl ExecutionMutation {
    async fn execute_workflow(
        &self,
        ctx: &Context<'_>,
        input: ExecuteWorkflowInput,
        options: Option<ExecuteWorkflowOptionsInput>,
    ) -> async_graphql::Result<ExecuteWorkflowPayload> {
        execute_workflow_checked(self.0.as_ref(), ctx, input, options).await
    }
    async fn rerun_session(
        &self,
        ctx: &Context<'_>,
        input: RerunSessionInput,
        options: Option<RerunSessionOptionsInput>,
    ) -> async_graphql::Result<SessionMutationPayload> {
        self.0
            .rerun_session_with_options(
                principal(ctx, Scope::Operate, true)?,
                input,
                options.unwrap_or_default(),
            )
            .await
            .map_err(ExecutionRejection::graphql)
    }
    async fn resume_session(
        &self,
        ctx: &Context<'_>,
        input: ResumeSessionInput,
        options: Option<ResumeSessionOptionsInput>,
    ) -> async_graphql::Result<SessionMutationPayload> {
        self.0
            .resume_session_with_options(
                principal(ctx, Scope::Operate, true)?,
                input,
                options.unwrap_or_default(),
            )
            .await
            .map_err(ExecutionRejection::graphql)
    }
    async fn stop_session(
        &self,
        ctx: &Context<'_>,
        input: StopSessionInput,
    ) -> async_graphql::Result<SessionMutationPayload> {
        self.0
            .stop_session(principal(ctx, Scope::Operate, true)?, input)
            .await
            .map_err(ExecutionRejection::graphql)
    }
    async fn continue_session(
        &self,
        ctx: &Context<'_>,
        input: ContinueSessionInput,
    ) -> async_graphql::Result<ControlPlaneResult> {
        self.0
            .continue_session(principal(ctx, Scope::Operate, true)?, input)
            .await
            .map_err(ExecutionRejection::graphql)
    }
}
