//! Executable Bots boundary backed by a host-injected provider.
mod types;
use crate::{RootKind, Scope, required_scope};
use async_graphql::{Context, ErrorExtensions, Object, async_trait::async_trait};
use std::sync::Arc;
pub use types::*;

/// Immutable identity supplied by the authenticated host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BotPrincipal {
    pub id: String,
    pub locally_trusted: bool,
    pub scope: Scope,
}

/// Provider error returned without fabricating successful payloads.
#[derive(Debug, Clone)]
pub struct BotError {
    pub code: String,
    pub message: String,
}
impl BotError {
    fn graphql(self) -> async_graphql::Error {
        async_graphql::Error::new(self.message).extend_with(|_, ext| ext.set("code", self.code))
    }
}

#[async_trait]
pub trait BotsProvider: Send + Sync + 'static {
    async fn bots(
        &self,
        principal: &BotPrincipal,
        filter: Option<BotFilter>,
    ) -> Result<BotListPayload, BotError>;
    async fn bot(
        &self,
        principal: &BotPrincipal,
        bot_id: String,
        remote: Option<String>,
    ) -> Result<BotDetailPayload, BotError>;
    async fn bot_activity(
        &self,
        principal: &BotPrincipal,
        session_id: String,
        after_sequence: i32,
        limit: i32,
        wait_ms: i32,
        remote: Option<String>,
    ) -> Result<BotActivityPage, BotError>;
    async fn bot_memory(
        &self,
        principal: &BotPrincipal,
        bot_id: String,
        remote: Option<String>,
    ) -> Result<BotMemoryPayload, BotError>;
    async fn bot_memory_history(
        &self,
        principal: &BotPrincipal,
        bot_id: String,
        limit: i32,
        remote: Option<String>,
    ) -> Result<BotMemoryHistoryPayload, BotError>;
    async fn bot_memory_diff(
        &self,
        principal: &BotPrincipal,
        bot_id: String,
        change_id: String,
        remote: Option<String>,
    ) -> Result<BotMemoryDiffPayload, BotError>;
    async fn bot_job_history(
        &self,
        principal: &BotPrincipal,
        bot_id: String,
        job: Option<String>,
        limit: i32,
        remote: Option<String>,
    ) -> Result<BotJobHistoryPayload, BotError>;
    async fn bot_suggestions(
        &self,
        principal: &BotPrincipal,
        bot_id: String,
        status: Option<String>,
        remote: Option<String>,
    ) -> Result<BotSuggestionListPayload, BotError>;
    async fn create_bot(
        &self,
        principal: &BotPrincipal,
        input: CreateBotInput,
    ) -> Result<BotMutationPayload, BotError>;
    async fn update_bot(
        &self,
        principal: &BotPrincipal,
        input: UpdateBotInput,
    ) -> Result<BotMutationPayload, BotError>;
    async fn set_bot_paused(
        &self,
        principal: &BotPrincipal,
        input: SetBotPausedInput,
    ) -> Result<BotMutationPayload, BotError>;
    async fn remove_bot(
        &self,
        principal: &BotPrincipal,
        input: RemoveBotInput,
    ) -> Result<BotMutationPayload, BotError>;
    async fn set_bot_list_state(
        &self,
        principal: &BotPrincipal,
        input: SetBotListStateInput,
    ) -> Result<BotMutationPayload, BotError>;
    async fn answer_bot_request(
        &self,
        principal: &BotPrincipal,
        input: AnswerBotRequestInput,
    ) -> Result<BotRequestPayload, BotError>;
    async fn update_bot_memory(
        &self,
        principal: &BotPrincipal,
        input: UpdateBotMemoryInput,
    ) -> Result<BotMemoryChangePayload, BotError>;
    async fn undo_bot_memory_change(
        &self,
        principal: &BotPrincipal,
        input: UndoBotMemoryChangeInput,
    ) -> Result<BotMemoryChangePayload, BotError>;
    async fn capture_bot_feedback(
        &self,
        principal: &BotPrincipal,
        input: CaptureBotFeedbackInput,
    ) -> Result<BotMemoryChangePayload, BotError>;
    async fn run_bot_job(
        &self,
        principal: &BotPrincipal,
        input: RunBotJobInput,
    ) -> Result<BotJobPayload, BotError>;
    async fn decide_bot_suggestion(
        &self,
        principal: &BotPrincipal,
        input: DecideBotSuggestionInput,
    ) -> Result<BotSuggestionPayload, BotError>;
}
fn principal<'a>(
    ctx: &'a Context<'_>,
    kind: RootKind,
    field: &str,
) -> async_graphql::Result<&'a BotPrincipal> {
    let caller = ctx.data::<BotPrincipal>().map_err(|_| {
        async_graphql::Error::new("unauthenticated")
            .extend_with(|_, ext| ext.set("code", "UNAUTHENTICATED"))
    })?;
    if !required_scope(kind, field).is_some_and(|required| caller.scope.allows(required)) {
        return Err(async_graphql::Error::new("scope_insufficient")
            .extend_with(|_, ext| ext.set("code", "FORBIDDEN")));
    }
    Ok(caller)
}
fn validate_domain(value: Option<&str>, allowed: &[&str]) -> async_graphql::Result<()> {
    if value.is_some_and(|value| !allowed.contains(&value)) {
        return Err(async_graphql::Error::new("Invalid bot argument")
            .extend_with(|_, ext| ext.set("code", "INVALID_BOT")));
    }
    Ok(())
}

/// Composable roots; host must inject a principal for every request.
pub struct BotsQuery(pub Arc<dyn BotsProvider>);
pub struct BotsMutation(pub Arc<dyn BotsProvider>);
#[Object]
impl BotsQuery {
    async fn bots(
        &self,
        ctx: &Context<'_>,
        filter: Option<BotFilter>,
    ) -> async_graphql::Result<BotListPayload> {
        let caller = principal(ctx, RootKind::Query, "bots")?;
        validate_domain(
            filter
                .as_ref()
                .and_then(|filter| filter.group_by.as_deref()),
            &["none", "workspace"],
        )?;
        self.0.bots(caller, filter).await.map_err(BotError::graphql)
    }
    async fn bot(
        &self,
        ctx: &Context<'_>,
        bot_id: String,
        remote: Option<String>,
    ) -> async_graphql::Result<BotDetailPayload> {
        self.0
            .bot(principal(ctx, RootKind::Query, "bot")?, bot_id, remote)
            .await
            .map_err(BotError::graphql)
    }
    async fn bot_activity(
        &self,
        ctx: &Context<'_>,
        session_id: String,
        after_sequence: Option<i32>,
        limit: Option<i32>,
        wait_ms: Option<i32>,
        remote: Option<String>,
    ) -> async_graphql::Result<BotActivityPage> {
        self.0
            .bot_activity(
                principal(ctx, RootKind::Query, "botActivity")?,
                session_id,
                after_sequence.unwrap_or(0).max(0),
                limit.unwrap_or(200).clamp(1, 500),
                wait_ms.unwrap_or(0).clamp(0, 25_000),
                remote,
            )
            .await
            .map_err(BotError::graphql)
    }
    async fn bot_memory(
        &self,
        ctx: &Context<'_>,
        bot_id: String,
        remote: Option<String>,
    ) -> async_graphql::Result<BotMemoryPayload> {
        self.0
            .bot_memory(
                principal(ctx, RootKind::Query, "botMemory")?,
                bot_id,
                remote,
            )
            .await
            .map_err(BotError::graphql)
    }
    async fn bot_memory_history(
        &self,
        ctx: &Context<'_>,
        bot_id: String,
        limit: Option<i32>,
        remote: Option<String>,
    ) -> async_graphql::Result<BotMemoryHistoryPayload> {
        self.0
            .bot_memory_history(
                principal(ctx, RootKind::Query, "botMemoryHistory")?,
                bot_id,
                limit.unwrap_or(50),
                remote,
            )
            .await
            .map_err(BotError::graphql)
    }
    async fn bot_memory_diff(
        &self,
        ctx: &Context<'_>,
        bot_id: String,
        change_id: String,
        remote: Option<String>,
    ) -> async_graphql::Result<BotMemoryDiffPayload> {
        self.0
            .bot_memory_diff(
                principal(ctx, RootKind::Query, "botMemoryDiff")?,
                bot_id,
                change_id,
                remote,
            )
            .await
            .map_err(BotError::graphql)
    }
    async fn bot_job_history(
        &self,
        ctx: &Context<'_>,
        bot_id: String,
        job: Option<String>,
        limit: Option<i32>,
        remote: Option<String>,
    ) -> async_graphql::Result<BotJobHistoryPayload> {
        let caller = principal(ctx, RootKind::Query, "botJobHistory")?;
        validate_domain(job.as_deref(), &["upkeep", "look-around"])?;
        self.0
            .bot_job_history(caller, bot_id, job, limit.unwrap_or(50), remote)
            .await
            .map_err(BotError::graphql)
    }
    async fn bot_suggestions(
        &self,
        ctx: &Context<'_>,
        bot_id: String,
        status: Option<String>,
        remote: Option<String>,
    ) -> async_graphql::Result<BotSuggestionListPayload> {
        let caller = principal(ctx, RootKind::Query, "botSuggestions")?;
        validate_domain(
            status.as_deref(),
            &["open", "accepted", "started", "dismissed"],
        )?;
        self.0
            .bot_suggestions(caller, bot_id, status, remote)
            .await
            .map_err(BotError::graphql)
    }
}
#[Object]
impl BotsMutation {
    async fn create_bot(
        &self,
        ctx: &Context<'_>,
        input: CreateBotInput,
    ) -> async_graphql::Result<BotMutationPayload> {
        let caller = principal(ctx, RootKind::Mutation, "createBot")?;
        validate_domain(
            input.memory_upkeep.as_deref(),
            &["off", "nightly", "weekly"],
        )?;
        validate_domain(input.look_around.as_deref(), &["off", "nightly", "weekly"])?;
        self.0
            .create_bot(caller, input)
            .await
            .map_err(BotError::graphql)
    }
    async fn update_bot(
        &self,
        ctx: &Context<'_>,
        input: UpdateBotInput,
    ) -> async_graphql::Result<BotMutationPayload> {
        let caller = principal(ctx, RootKind::Mutation, "updateBot")?;
        validate_domain(
            input.memory_upkeep.as_deref(),
            &["off", "nightly", "weekly"],
        )?;
        validate_domain(input.look_around.as_deref(), &["off", "nightly", "weekly"])?;
        self.0
            .update_bot(caller, input)
            .await
            .map_err(BotError::graphql)
    }
    async fn set_bot_paused(
        &self,
        ctx: &Context<'_>,
        input: SetBotPausedInput,
    ) -> async_graphql::Result<BotMutationPayload> {
        self.0
            .set_bot_paused(principal(ctx, RootKind::Mutation, "setBotPaused")?, input)
            .await
            .map_err(BotError::graphql)
    }
    async fn remove_bot(
        &self,
        ctx: &Context<'_>,
        input: RemoveBotInput,
    ) -> async_graphql::Result<BotMutationPayload> {
        self.0
            .remove_bot(principal(ctx, RootKind::Mutation, "removeBot")?, input)
            .await
            .map_err(BotError::graphql)
    }
    async fn set_bot_list_state(
        &self,
        ctx: &Context<'_>,
        input: SetBotListStateInput,
    ) -> async_graphql::Result<BotMutationPayload> {
        self.0
            .set_bot_list_state(
                principal(ctx, RootKind::Mutation, "setBotListState")?,
                input,
            )
            .await
            .map_err(BotError::graphql)
    }
    async fn answer_bot_request(
        &self,
        ctx: &Context<'_>,
        input: AnswerBotRequestInput,
    ) -> async_graphql::Result<BotRequestPayload> {
        self.0
            .answer_bot_request(
                principal(ctx, RootKind::Mutation, "answerBotRequest")?,
                input,
            )
            .await
            .map_err(BotError::graphql)
    }
    async fn update_bot_memory(
        &self,
        ctx: &Context<'_>,
        input: UpdateBotMemoryInput,
    ) -> async_graphql::Result<BotMemoryChangePayload> {
        self.0
            .update_bot_memory(
                principal(ctx, RootKind::Mutation, "updateBotMemory")?,
                input,
            )
            .await
            .map_err(BotError::graphql)
    }
    async fn undo_bot_memory_change(
        &self,
        ctx: &Context<'_>,
        input: UndoBotMemoryChangeInput,
    ) -> async_graphql::Result<BotMemoryChangePayload> {
        self.0
            .undo_bot_memory_change(
                principal(ctx, RootKind::Mutation, "undoBotMemoryChange")?,
                input,
            )
            .await
            .map_err(BotError::graphql)
    }
    async fn capture_bot_feedback(
        &self,
        ctx: &Context<'_>,
        input: CaptureBotFeedbackInput,
    ) -> async_graphql::Result<BotMemoryChangePayload> {
        self.0
            .capture_bot_feedback(
                principal(ctx, RootKind::Mutation, "captureBotFeedback")?,
                input,
            )
            .await
            .map_err(BotError::graphql)
    }
    async fn run_bot_job(
        &self,
        ctx: &Context<'_>,
        input: RunBotJobInput,
    ) -> async_graphql::Result<BotJobPayload> {
        let caller = principal(ctx, RootKind::Mutation, "runBotJob")?;
        validate_domain(Some(&input.job), &["upkeep", "look-around"])?;
        self.0
            .run_bot_job(caller, input)
            .await
            .map_err(BotError::graphql)
    }
    async fn decide_bot_suggestion(
        &self,
        ctx: &Context<'_>,
        input: DecideBotSuggestionInput,
    ) -> async_graphql::Result<BotSuggestionPayload> {
        let caller = principal(ctx, RootKind::Mutation, "decideBotSuggestion")?;
        validate_domain(Some(&input.decision), &["accept", "dismiss"])?;
        self.0
            .decide_bot_suggestion(caller, input)
            .await
            .map_err(BotError::graphql)
    }
}
