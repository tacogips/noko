//! Phase 6 Ask GraphQL boundary, backed only by a host-injected provider.
use crate::Scope;
use async_graphql::{Context, ErrorExtensions, InputObject, Json, Object, SimpleObject};
use std::{future::Future, pin::Pin, sync::Arc};

#[derive(Clone, InputObject)]
pub struct StartAskInput {
    pub message: String,
    pub context: Option<AskContextInput>,
    pub selection: Option<AskSelectionInput>,
    pub draft_definition: Option<Json<serde_json::Value>>,
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct SendAskMessageInput {
    pub conversation_id: String,
    pub message: String,
    pub context: Option<AskContextInput>,
    pub draft_definition: Option<Json<serde_json::Value>>,
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct AskActionInput {
    pub conversation_id: String,
    pub action_id: String,
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct AskConversationInput {
    pub conversation_id: String,
    pub remote: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct AskContextInput {
    pub kind: String,
    pub id: Option<String>,
}

#[derive(Clone, InputObject)]
pub struct AskSelectionInput {
    pub vendor: Option<String>,
    pub provider_instance_id: Option<String>,
    pub model: Option<String>,
    pub effort: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct AskContext {
    pub kind: String,
    pub id: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct AskSelection {
    pub vendor: Option<String>,
    pub provider_instance_id: Option<String>,
    pub model: Option<String>,
    pub effort: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct AskConversation {
    pub conversation_id: String,
    pub title: String,
    pub context: AskContext,
    pub selection: AskSelection,
    pub turn: Option<AskTurn>,
    pub usage: AskUsage,
    pub created_at: String,
    pub updated_at: String,
}

#[derive(Clone, SimpleObject)]
pub struct AskTurn {
    pub turn_id: String,
    pub status: String,
    pub started_at: String,
    pub finished_at: Option<String>,
    pub backend: String,
    pub provider_instance_id: String,
    pub model: Option<String>,
    pub tool_transport: String,
    pub limited_policy: bool,
    pub error: Option<AskTurnError>,
    pub runner_id: String,
    pub heartbeat_at: String,
    pub tool_calls: i32,
    pub tool_bytes: i32,
}

#[derive(Clone, SimpleObject)]
pub struct AskTurnError {
    pub code: String,
    pub message: String,
}

#[derive(Clone, SimpleObject)]
pub struct AskUsage {
    pub turns: i32,
    pub tool_calls: i32,
    pub tool_bytes: i32,
}

#[derive(Clone, SimpleObject)]
pub struct AskMessage {
    pub seq: i32,
    pub role: String,
    pub text: String,
    pub turn_id: String,
    pub citations: Vec<AskRef>,
    pub truncated: bool,
    pub created_at: String,
}

#[derive(Clone, SimpleObject)]
pub struct AskRef {
    pub kind: String,
    pub id: String,
    pub session_id: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct AskAction {
    pub action_id: String,
    pub conversation_id: String,
    pub turn_id: String,
    pub kind: String,
    pub target: Json<serde_json::Value>,
    pub reason: String,
    pub status: String,
    pub created_at: String,
    pub expires_at: String,
    pub decided_at: Option<String>,
    pub decision: Option<String>,
    pub decided_by: Option<String>,
    pub result: Option<AskActionResult>,
}

#[derive(Clone, SimpleObject)]
pub struct AskActionResult {
    pub ok: bool,
    pub summary: Option<String>,
    pub ids: Vec<String>,
    pub code: Option<String>,
    pub message: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct AskLimits {
    pub user_message_bytes: i32,
    pub assistant_message_bytes: i32,
    pub messages_per_conversation: i32,
    pub conversations_per_store: i32,
    pub history_messages: i32,
    pub history_message_characters: i32,
    pub turns_per_conversation: i32,
    pub tool_calls_per_turn: i32,
    pub tool_calls_per_conversation: i32,
    pub tool_result_bytes: i32,
    pub tool_bytes_per_turn: i32,
    pub tool_bytes_per_conversation: i32,
    pub rounds_per_turn: i32,
    pub turn_deadline_seconds: i32,
    pub draft_definition_bytes: i32,
    pub actions_per_turn: i32,
    pub action_lifetime_seconds: i32,
    pub context_summary_bytes: i32,
}

#[derive(Clone, SimpleObject)]
pub struct AskConversationPayload {
    pub conversation: AskConversation,
    pub messages: Vec<AskMessage>,
    pub actions: Vec<AskAction>,
    pub limits: AskLimits,
    pub warnings: Vec<String>,
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct AskConversationListPayload {
    pub conversations: Vec<AskConversation>,
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct AskActivityPage {
    pub events: Vec<BotActivityEvent>,
    pub state: Option<BotActivityState>,
    pub last_sequence: i32,
    pub first_retained_sequence: i32,
    pub truncated: bool,
    pub activity_source: String,
    pub turn_status: String,
    pub origin: BotOrigin,
}

#[derive(Clone, SimpleObject)]
pub struct BotActivityEvent {
    pub session_id: String,
    pub seq: i32,
    pub execution_id: Option<String>,
    pub at: String,
    pub kind: String,
    pub payload: crate::registry::WorkflowJsonObject,
}

#[derive(Clone, SimpleObject)]
pub struct BotActivityToolCall {
    pub tool_call_id: String,
    pub title: Option<String>,
    pub tool_kind: Option<String>,
    pub status: Option<String>,
    pub locations: Option<Vec<BotActivityLocation>>,
    pub updated_at: String,
}

#[derive(Clone, SimpleObject)]
pub struct BotActivityLocation {
    pub path: String,
    pub line: Option<i32>,
}

#[derive(Clone, SimpleObject)]
pub struct BotActivitySubagent {
    pub sub_session_id: String,
    pub title: Option<String>,
    pub state: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct BotActivityStop {
    pub stop_reason: String,
    pub limited: bool,
    pub limited_reset_at: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct BotActivityState {
    pub source: String,
    pub current_execution_id: Option<String>,
    pub current_step_id: Option<String>,
    pub current_node_id: Option<String>,
    pub backend: Option<String>,
    pub requested_model: Option<String>,
    pub reported_model: Option<String>,
    pub tool_calls: Vec<BotActivityToolCall>,
    pub plans: Vec<BotActivityPlan>,
    pub mode: Option<String>,
    pub commands: Vec<String>,
    pub config_options: Json<serde_json::Value>,
    pub usage: Option<Json<serde_json::Value>>,
    pub subagents: Vec<BotActivitySubagent>,
    pub pending_request_ids: Vec<String>,
    pub last_stop: Option<BotActivityStop>,
    pub last_message_line: Option<String>,
    pub last_event_at: Option<String>,
}

#[derive(Clone, SimpleObject)]
pub struct BotOrigin {
    pub remote: String,
    pub server_id: Option<String>,
    pub server_name: Option<String>,
    pub verified: bool,
    pub connection: String,
    pub observed_at: String,
}

#[derive(Clone, SimpleObject)]
pub struct BotActivityPlan {
    pub plan_id: String,
    pub entries: Vec<BotActivityPlanEntry>,
}

#[derive(Clone, SimpleObject)]
pub struct BotActivityPlanEntry {
    pub content: String,
    pub status: String,
    pub priority: String,
}

/// Authority supplied by the authenticated host, never by GraphQL input.
#[derive(Clone)]
pub struct AskPrincipal {
    /// Stable identity supplied by the authenticated host.
    pub id: String,
    pub scope: Scope,
    /// True for paired credentials; false only for a trusted local owner.
    pub paired: bool,
}

/// Stable, opaque control error returned by the provider.
#[derive(Debug, Clone)]
pub struct AskControlError {
    pub code: String,
    pub message: String,
}
impl AskControlError {
    fn graphql(self) -> async_graphql::Error {
        async_graphql::Error::new(self.message).extend_with(|_, ext| ext.set("code", self.code))
    }
}

pub type AskFuture<'a, T> = Pin<Box<dyn Future<Output = Result<T, AskControlError>> + Send + 'a>>;

/// The five kinds of immutable provider-resolved proposals.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AskActionKind {
    StopSession,
    RerunSession,
    AnswerBotRequest,
    SetBotPaused,
    ApplyWorkflow,
}
impl AskActionKind {
    #[must_use]
    pub const fn required_scope(self) -> Scope {
        match self {
            Self::StopSession
            | Self::RerunSession
            | Self::AnswerBotRequest
            | Self::SetBotPaused
            | Self::ApplyWorkflow => Scope::Operate,
        }
    }
}

/// A provider-owned immutable snapshot. Confirmation must atomically compare and
/// claim this exact snapshot; a changed or replaced record must fail closed.
pub trait AskProposal: Send + Sync {
    fn kind(&self) -> AskActionKind;
    fn confirm(
        self: Box<Self>,
        principal: AskPrincipal,
    ) -> AskFuture<'static, AskConversationPayload>;
}

/// Async domain boundary. No production implementation or fallback is supplied.
pub trait AskProvider: Send + Sync {
    fn conversations(
        &self,
        principal: AskPrincipal,
        remote: Option<String>,
    ) -> AskFuture<'_, AskConversationListPayload>;
    fn conversation(
        &self,
        principal: AskPrincipal,
        id: String,
        remote: Option<String>,
    ) -> AskFuture<'_, AskConversationPayload>;
    fn activity(
        &self,
        principal: AskPrincipal,
        id: String,
        after: i32,
        limit: i32,
        wait_ms: i32,
        remote: Option<String>,
    ) -> AskFuture<'_, AskActivityPage>;
    fn start(
        &self,
        principal: AskPrincipal,
        input: StartAskInput,
    ) -> AskFuture<'_, AskConversationPayload>;
    fn send(
        &self,
        principal: AskPrincipal,
        input: SendAskMessageInput,
    ) -> AskFuture<'_, AskConversationPayload>;
    fn cancel(
        &self,
        principal: AskPrincipal,
        input: AskConversationInput,
    ) -> AskFuture<'_, AskConversationPayload>;
    fn proposal(
        &self,
        principal: AskPrincipal,
        input: AskActionInput,
    ) -> AskFuture<'_, Box<dyn AskProposal>>;
    fn dismiss(
        &self,
        principal: AskPrincipal,
        input: AskActionInput,
    ) -> AskFuture<'_, AskConversationPayload>;
    fn remove(
        &self,
        principal: AskPrincipal,
        input: AskConversationInput,
    ) -> AskFuture<'_, AskConversationListPayload>;
}

fn principal(
    ctx: &Context<'_>,
    required: Scope,
    remote: Option<&str>,
) -> async_graphql::Result<AskPrincipal> {
    let principal = ctx.data::<AskPrincipal>().map_err(|_| {
        async_graphql::Error::new("unauthenticated")
            .extend_with(|_, ext| ext.set("code", "UNAUTHENTICATED"))
    })?;
    if principal.id.trim().is_empty() {
        return Err(async_graphql::Error::new("unauthenticated")
            .extend_with(|_, ext| ext.set("code", "UNAUTHENTICATED")));
    }
    if !principal.scope.allows(required) {
        return Err(async_graphql::Error::new("scope_insufficient")
            .extend_with(|_, ext| ext.set("code", "FORBIDDEN")));
    }
    if principal.paired && remote.is_some_and(|name| name != "local") {
        return Err(async_graphql::Error::new("remote_forbidden")
            .extend_with(|_, ext| ext.set("code", "FORBIDDEN")));
    }
    Ok(principal.clone())
}

/// Composable query roots for a host-supplied provider.
pub struct AskQuery(pub Arc<dyn AskProvider>);
/// Composable mutation roots for a host-supplied provider.
pub struct AskMutation(pub Arc<dyn AskProvider>);

#[Object]
impl AskQuery {
    async fn ask_conversations(
        &self,
        ctx: &Context<'_>,
        remote: Option<String>,
    ) -> async_graphql::Result<AskConversationListPayload> {
        self.0
            .conversations(principal(ctx, Scope::Read, remote.as_deref())?, remote)
            .await
            .map_err(AskControlError::graphql)
    }
    async fn ask_conversation(
        &self,
        ctx: &Context<'_>,
        conversation_id: String,
        remote: Option<String>,
    ) -> async_graphql::Result<AskConversationPayload> {
        self.0
            .conversation(
                principal(ctx, Scope::Read, remote.as_deref())?,
                conversation_id,
                remote,
            )
            .await
            .map_err(AskControlError::graphql)
    }
    async fn ask_activity(
        &self,
        ctx: &Context<'_>,
        conversation_id: String,
        #[graphql(default = 0)] after_sequence: i32,
        #[graphql(default = 200)] limit: i32,
        #[graphql(default = 0)] wait_ms: i32,
        remote: Option<String>,
    ) -> async_graphql::Result<AskActivityPage> {
        self.0
            .activity(
                principal(ctx, Scope::Read, remote.as_deref())?,
                conversation_id,
                after_sequence.max(0),
                limit.clamp(1, 500),
                wait_ms.clamp(0, 25_000),
                remote,
            )
            .await
            .map_err(AskControlError::graphql)
    }
}
#[Object]
impl AskMutation {
    async fn start_ask(
        &self,
        ctx: &Context<'_>,
        input: StartAskInput,
    ) -> async_graphql::Result<AskConversationPayload> {
        self.0
            .start(
                principal(ctx, Scope::Operate, input.remote.as_deref())?,
                input,
            )
            .await
            .map_err(AskControlError::graphql)
    }
    async fn send_ask_message(
        &self,
        ctx: &Context<'_>,
        input: SendAskMessageInput,
    ) -> async_graphql::Result<AskConversationPayload> {
        self.0
            .send(
                principal(ctx, Scope::Operate, input.remote.as_deref())?,
                input,
            )
            .await
            .map_err(AskControlError::graphql)
    }
    async fn cancel_ask(
        &self,
        ctx: &Context<'_>,
        input: AskConversationInput,
    ) -> async_graphql::Result<AskConversationPayload> {
        self.0
            .cancel(
                principal(ctx, Scope::Operate, input.remote.as_deref())?,
                input,
            )
            .await
            .map_err(AskControlError::graphql)
    }
    async fn confirm_ask_action(
        &self,
        ctx: &Context<'_>,
        input: AskActionInput,
    ) -> async_graphql::Result<AskConversationPayload> {
        let caller = principal(ctx, Scope::Operate, input.remote.as_deref())?;
        let proposal = self
            .0
            .proposal(caller.clone(), input)
            .await
            .map_err(AskControlError::graphql)?;
        if !caller.scope.allows(proposal.kind().required_scope()) {
            return Err(async_graphql::Error::new("scope_insufficient")
                .extend_with(|_, ext| ext.set("code", "FORBIDDEN")));
        }
        proposal
            .confirm(caller)
            .await
            .map_err(AskControlError::graphql)
    }
    async fn dismiss_ask_action(
        &self,
        ctx: &Context<'_>,
        input: AskActionInput,
    ) -> async_graphql::Result<AskConversationPayload> {
        self.0
            .dismiss(
                principal(ctx, Scope::Operate, input.remote.as_deref())?,
                input,
            )
            .await
            .map_err(AskControlError::graphql)
    }
    async fn remove_ask_conversation(
        &self,
        ctx: &Context<'_>,
        input: AskConversationInput,
    ) -> async_graphql::Result<AskConversationListPayload> {
        self.0
            .remove(
                principal(ctx, Scope::Operate, input.remote.as_deref())?,
                input,
            )
            .await
            .map_err(AskControlError::graphql)
    }
}
