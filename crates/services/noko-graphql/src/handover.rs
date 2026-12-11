//! Typed task-handover GraphQL boundary. Storage authority is supplied by the host.

mod claimed;
mod disk;
mod force_orphan;
mod producer;
mod runtime;
mod suspension;
pub use disk::{HandoverHost, HandoverPlacement, HandoverRuntimeBinding, HostTaskHandoverProvider};
pub use producer::{RuntimeEvidencePublisher, RuntimePublisherError};
pub use runtime::{
    DirectRuntimeAttempt, HandoverPrincipalPolicy, RuntimeAttempt, RuntimeHandoverHost,
};

use std::sync::Arc;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use zeroize::Zeroizing;

use async_graphql::{
    Context, InputObject, Object, ScalarType, SimpleObject, async_trait::async_trait,
};

use crate::{
    registry::{RegistryPrincipal, WorkflowJsonObject},
    validate_decoded_report_size,
};

/// A normalized, non-sensitive domain rejection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HandoverErrorCode {
    NotFound,
    InvalidInput,
    Conflict,
    Unauthorized,
    Internal,
}

/// Decode an opaque lease token, rejecting malformed or incorrectly sized values.
pub fn decode_lease_token(value: &str) -> Result<Zeroizing<Vec<u8>>, HandoverErrorCode> {
    let bytes = Zeroizing::new(
        URL_SAFE_NO_PAD
            .decode(value)
            .map_err(|_| HandoverErrorCode::Unauthorized)?,
    );
    if bytes.len() != 32 {
        return Err(HandoverErrorCode::Unauthorized);
    }
    Ok(bytes)
}

/// Encode a lease credential for transport.
#[must_use]
pub fn encode_lease_token(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

/// A rejection exposed as part of a handover response.
#[derive(Debug, Clone, SimpleObject)]
#[graphql(name = "TaskHandoverGraphQLError")]
pub struct HandoverError {
    pub code: String,
    pub message: String,
}

impl From<HandoverErrorCode> for HandoverError {
    fn from(value: HandoverErrorCode) -> Self {
        let (code, message) = match value {
            HandoverErrorCode::NotFound => ("not_found", "handover was not found"),
            HandoverErrorCode::InvalidInput => ("invalid_input", "invalid handover input"),
            HandoverErrorCode::Conflict => {
                ("conflict", "handover state conflicts with the request")
            }
            HandoverErrorCode::Unauthorized => ("unauthorized", "handover request is unauthorized"),
            HandoverErrorCode::Internal => ("internal", "handover provider failed"),
        };
        Self {
            code: code.into(),
            message: message.into(),
        }
    }
}

#[derive(Clone, SimpleObject)]
#[graphql(name = "HandoverPacket")]
pub struct HandoverPacket {
    pub handover_id: String,
    pub task_id: String,
    pub digest: String,
    pub reason_kind: String,
    pub resume_step_id: String,
    pub brief: String,
    pub packet: WorkflowJsonObject,
}

#[derive(Clone, SimpleObject)]
pub struct TaskHandoverSummary {
    pub task_id: String,
    pub handover_id: String,
    pub reason_kind: String,
    pub required_traits: Vec<String>,
    pub needs_answer: bool,
    pub question_text: Option<String>,
    pub created_at: String,
}

#[derive(InputObject)]
pub struct RequestTaskHandoverInput {
    pub task_id: String,
    pub reason: String,
    pub immediate: Option<bool>,
    pub target: Option<String>,
    pub sinks: Option<Vec<String>>,
}

#[derive(InputObject)]
pub struct AnswerTaskInput {
    pub task_id: String,
    pub question_id: String,
    pub answer: WorkflowJsonObject,
    pub principal: Option<String>,
}

#[derive(InputObject)]
pub struct TakeoverTaskInput {
    pub task_id: String,
    pub handover_id: Option<String>,
    pub host_id: Option<String>,
    pub traits: Option<Vec<String>>,
    pub principal: Option<String>,
    pub force_orphan: Option<bool>,
    pub backend: Option<String>,
    pub model: Option<String>,
}

#[derive(InputObject)]
pub struct ReportAttemptInput {
    pub attempt_id: String,
    pub token: String,
    pub snapshot: WorkflowJsonObject,
    pub deliverables: Vec<WorkflowJsonObject>,
}

#[derive(Clone, SimpleObject)]
#[graphql(name = "HandoverAnswerPayload")]
pub struct HandoverAnswer {
    pub question_id: String,
    pub payload: WorkflowJsonObject,
    pub answered_by: WorkflowJsonObject,
    pub answered_at: String,
}

#[derive(Default, SimpleObject)]
pub struct TaskHandoverPayload {
    pub handover: Option<HandoverPacket>,
    pub errors: Vec<HandoverError>,
}
#[derive(Default, SimpleObject)]
pub struct TasksAwaitingHandoverPayload {
    pub tasks: Vec<TaskHandoverSummary>,
    pub errors: Vec<HandoverError>,
}
#[derive(Default, SimpleObject)]
pub struct TaskHandoverMutationPayload {
    pub task_id: Option<String>,
    pub task_state: Option<String>,
    pub decision_kind: Option<String>,
    pub request_id: Option<String>,
    pub errors: Vec<HandoverError>,
}
#[derive(Default, SimpleObject)]
pub struct TakeoverTaskPayload {
    pub host_id: Option<String>,
    pub attempt_id: Option<String>,
    pub session_id: Option<String>,
    pub fence: Option<i32>,
    pub expires_at: Option<String>,
    pub heartbeat_token: Option<String>,
    pub heartbeat_ms: Option<i32>,
    pub packet: Option<HandoverPacket>,
    pub answer: Option<HandoverAnswer>,
    pub errors: Vec<HandoverError>,
}
#[derive(Default, SimpleObject)]
pub struct LeaseStatePayload {
    pub attempt_id: String,
    pub fence: i32,
    pub expires_at: Option<String>,
    pub fenced: bool,
    pub errors: Vec<HandoverError>,
}
#[derive(Default, SimpleObject)]
pub struct ReportAttemptPayload {
    pub attempt_id: Option<String>,
    pub task_state: Option<String>,
    pub decision_kind: Option<String>,
    pub handover_id: Option<String>,
    pub errors: Vec<HandoverError>,
}

/// Host-owned authority. The principal is injected by authentication, never from input.
#[async_trait]
pub trait TaskHandoverProvider: Send + Sync + 'static {
    async fn task_handover(
        &self,
        actor: &RegistryPrincipal,
        task_id: String,
        handover_id: Option<String>,
    ) -> Result<Option<HandoverPacket>, HandoverErrorCode>;
    async fn tasks_awaiting_handover(
        &self,
        actor: &RegistryPrincipal,
        traits: Option<Vec<String>>,
    ) -> Result<Vec<TaskHandoverSummary>, HandoverErrorCode>;
    async fn request_task_handover(
        &self,
        actor: &RegistryPrincipal,
        input: RequestTaskHandoverInput,
    ) -> Result<TaskHandoverMutationPayload, HandoverErrorCode>;
    async fn answer_task(
        &self,
        actor: &RegistryPrincipal,
        input: AnswerTaskInput,
    ) -> Result<TaskHandoverMutationPayload, HandoverErrorCode>;
    async fn takeover_task(
        &self,
        actor: &RegistryPrincipal,
        input: TakeoverTaskInput,
    ) -> Result<TakeoverTaskPayload, HandoverErrorCode>;
    async fn heartbeat_attempt(
        &self,
        actor: &RegistryPrincipal,
        attempt_id: String,
        token: String,
    ) -> Result<LeaseStatePayload, HandoverErrorCode>;
    async fn report_attempt(
        &self,
        actor: &RegistryPrincipal,
        input: ReportAttemptInput,
    ) -> Result<ReportAttemptPayload, HandoverErrorCode>;
}

/// Executable handover query root.
pub struct HandoverQuery(pub Arc<dyn TaskHandoverProvider>);
/// Executable handover mutation root.
pub struct HandoverMutation(pub Arc<dyn TaskHandoverProvider>);

fn actor<'a>(ctx: &'a Context<'_>) -> Result<&'a RegistryPrincipal, HandoverErrorCode> {
    ctx.data_opt::<RegistryPrincipal>()
        .ok_or(HandoverErrorCode::Unauthorized)
}

#[Object(name = "TaskHandoverQuery")]
impl HandoverQuery {
    async fn task_handover(
        &self,
        ctx: &Context<'_>,
        task_id: String,
        handover_id: Option<String>,
    ) -> TaskHandoverPayload {
        let result = match actor(ctx) {
            Ok(actor) => self.0.task_handover(actor, task_id, handover_id).await,
            Err(error) => Err(error),
        };
        match result {
            Ok(handover) => TaskHandoverPayload {
                handover,
                errors: vec![],
            },
            Err(error) => TaskHandoverPayload {
                errors: vec![error.into()],
                ..Default::default()
            },
        }
    }
    async fn tasks_awaiting_handover(
        &self,
        ctx: &Context<'_>,
        traits: Option<Vec<String>>,
    ) -> TasksAwaitingHandoverPayload {
        let result = match actor(ctx) {
            Ok(actor) => self.0.tasks_awaiting_handover(actor, traits).await,
            Err(error) => Err(error),
        };
        match result {
            Ok(tasks) => TasksAwaitingHandoverPayload {
                tasks,
                errors: vec![],
            },
            Err(error) => TasksAwaitingHandoverPayload {
                errors: vec![error.into()],
                ..Default::default()
            },
        }
    }
}

#[Object(name = "TaskHandoverMutation")]
impl HandoverMutation {
    async fn request_task_handover(
        &self,
        ctx: &Context<'_>,
        input: RequestTaskHandoverInput,
    ) -> TaskHandoverMutationPayload {
        let result = match actor(ctx) {
            Ok(actor) => self.0.request_task_handover(actor, input).await,
            Err(error) => Err(error),
        };
        result.unwrap_or_else(|error| TaskHandoverMutationPayload {
            errors: vec![error.into()],
            ..Default::default()
        })
    }
    async fn answer_task(
        &self,
        ctx: &Context<'_>,
        input: AnswerTaskInput,
    ) -> TaskHandoverMutationPayload {
        let result = match actor(ctx) {
            Ok(actor)
                if input
                    .principal
                    .as_ref()
                    .is_none_or(|principal| principal == &actor.id) =>
            {
                self.0.answer_task(actor, input).await
            }
            Ok(_) => Err(HandoverErrorCode::Unauthorized),
            Err(error) => Err(error),
        };
        result.unwrap_or_else(|error| TaskHandoverMutationPayload {
            errors: vec![error.into()],
            ..Default::default()
        })
    }
    async fn takeover_task(
        &self,
        ctx: &Context<'_>,
        input: TakeoverTaskInput,
    ) -> TakeoverTaskPayload {
        let result = match actor(ctx) {
            Ok(actor)
                if input
                    .principal
                    .as_ref()
                    .is_none_or(|principal| principal == &actor.id) =>
            {
                self.0.takeover_task(actor, input).await
            }
            Ok(_) => Err(HandoverErrorCode::Unauthorized),
            Err(error) => Err(error),
        };
        result.unwrap_or_else(|error| TakeoverTaskPayload {
            errors: vec![error.into()],
            ..Default::default()
        })
    }
    async fn heartbeat_attempt(
        &self,
        ctx: &Context<'_>,
        attempt_id: String,
        token: String,
    ) -> LeaseStatePayload {
        let result = match actor(ctx) {
            Ok(actor) => self.0.heartbeat_attempt(actor, attempt_id, token).await,
            Err(error) => Err(error),
        };
        result.unwrap_or_else(|error| LeaseStatePayload {
            errors: vec![error.into()],
            ..Default::default()
        })
    }
    async fn report_attempt(
        &self,
        ctx: &Context<'_>,
        input: ReportAttemptInput,
    ) -> ReportAttemptPayload {
        let result = match actor(ctx) {
            Ok(actor) => match report_size(&input) {
                Ok(()) => self.0.report_attempt(actor, input).await,
                Err(error) => Err(error),
            },
            Err(error) => Err(error),
        };
        result.unwrap_or_else(|error| ReportAttemptPayload {
            errors: vec![error.into()],
            ..Default::default()
        })
    }
}

fn report_size(input: &ReportAttemptInput) -> Result<(), HandoverErrorCode> {
    let snapshot = input
        .snapshot
        .to_value()
        .into_json()
        .map_err(|_| HandoverErrorCode::InvalidInput)?;
    let deliverables = input
        .deliverables
        .iter()
        .map(|item| item.to_value().into_json())
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| HandoverErrorCode::InvalidInput)?;
    // Encode the decoded input, not its potentially escaped GraphQL transport representation.
    let value = serde_json::json!({ "attemptId": input.attempt_id, "token": input.token, "snapshot": snapshot, "deliverables": deliverables });
    let bytes = serde_json::to_vec(&value).map_err(|_| HandoverErrorCode::InvalidInput)?;
    validate_decoded_report_size(bytes.len()).map_err(|_| HandoverErrorCode::InvalidInput)
}
