//! Owner-scoped manager control over the durable execution journal.
use crate::execution::{ExecutionPrincipal, ExecutionProvider, ResumeSessionInput};
use async_graphql::{Context, ErrorExtensions, InputObject, Json, Object, SimpleObject};
use noko_clock::Clock;
use noko_session::{
    CommunicationId, MessageDeliveryKind, MessageLifecycleStatus, SessionId, StoreError,
    WorkflowMessage,
};
use noko_store_sqlite::manager_control::ManagerPublication;
use serde_json::{Value, json};
use std::sync::Arc;

pub(crate) struct ManagerQuery(pub Arc<dyn ExecutionProvider>);
pub(crate) struct ManagerMutation(pub Arc<dyn ExecutionProvider>);
#[derive(SimpleObject)]
struct ManagerSessionView {
    session: Json<Value>,
    messages: Json<Value>,
}
#[derive(InputObject)]
struct SendManagerMessageInput {
    workflow_id: String,
    workflow_execution_id: String,
    message: Option<String>,
    actions: Option<Json<Value>>,
    attachments: Option<Json<Value>>,
    idempotency_key: Option<String>,
    manager_session_id: Option<String>,
    manager_node_exec_id: Option<String>,
}
#[derive(InputObject)]
struct ReplayCommunicationInput {
    workflow_id: String,
    workflow_execution_id: String,
    communication_id: String,
    reason: Option<String>,
    idempotency_key: Option<String>,
    manager_session_id: Option<String>,
}
#[derive(InputObject)]
struct RetryCommunicationDeliveryInput {
    workflow_id: String,
    workflow_execution_id: String,
    communication_id: String,
    reason: Option<String>,
    idempotency_key: Option<String>,
    manager_session_id: Option<String>,
}
#[derive(SimpleObject)]
struct ManagerIntentSummary {
    kind: String,
    target_id: Option<String>,
    reason: Option<String>,
}
#[derive(SimpleObject)]
struct SendManagerMessagePayload {
    accepted: bool,
    manager_message_id: String,
    parsed_intent: Vec<ManagerIntentSummary>,
    created_communication_ids: Vec<String>,
    queued_node_ids: Vec<String>,
    rejection_reason: Option<String>,
    workflow_id: String,
    workflow_execution_id: String,
    manager_session_id: String,
}
#[derive(SimpleObject)]
struct ReplayCommunicationPayload {
    source_communication_id: String,
    workflow_execution_id: String,
    replayed_communication_id: String,
    status: String,
}
#[derive(SimpleObject)]
struct RetryCommunicationDeliveryPayload {
    communication_id: String,
    active_delivery_attempt_id: String,
    status: String,
}
fn err(code: &str, message: &str) -> async_graphql::Error {
    async_graphql::Error::new(message).extend_with(|_, e| e.set("code", code))
}
fn missing() -> async_graphql::Error {
    err("SESSION_NOT_FOUND", "Session not found")
}
fn store_error(e: StoreError) -> async_graphql::Error {
    match e {
        StoreError::NotFound => missing(),
        StoreError::InvocationConflict => err("IDEMPOTENCY_CONFLICT", "Idempotency conflict"),
        StoreError::TerminalSnapshotConflict => err("SESSION_TERMINAL", "Session is terminal"),
        StoreError::Backend(ref s) if s == "MANAGER_SESSION_MISMATCH" => {
            err("MANAGER_SESSION_MISMATCH", "Manager session mismatch")
        }
        _ => err("INVALID_INPUT", "Invalid manager request"),
    }
}
fn principal<'a>(
    ctx: &'a Context<'_>,
    scope: crate::Scope,
) -> async_graphql::Result<&'a ExecutionPrincipal> {
    let p = ctx.data::<ExecutionPrincipal>()?;
    if !p.scope().allows(scope) {
        return Err(err("scope_insufficient", "Scope insufficient"));
    }
    Ok(p)
}
fn store(
    provider: &dyn ExecutionProvider,
) -> async_graphql::Result<Arc<noko_store_sqlite::session::SqliteStore>> {
    provider.manager_store().ok_or_else(missing)
}
#[Object]
impl ManagerQuery {
    async fn manager_session(
        &self,
        ctx: &Context<'_>,
        manager_session_id: Option<String>,
    ) -> async_graphql::Result<Option<ManagerSessionView>> {
        let p = principal(ctx, crate::Scope::Read)?;
        let store = store(self.0.as_ref())?;
        let Some(manager_id) = manager_session_id else {
            return Ok(None);
        };
        let Some(id) = store
            .manager_session(&manager_id, p.id())
            .map_err(store_error)?
        else {
            return Ok(None);
        };
        let (_, snapshot) = store
            .load_owned_snapshot(&id, p.id())
            .map_err(store_error)?
            .ok_or_else(missing)?;
        let messages = store.manager_messages(&id, p.id()).map_err(store_error)?;
        Ok(Some(ManagerSessionView {
            session: Json(json!(snapshot)),
            messages: Json(json!(messages)),
        }))
    }
}
struct Op<'a> {
    workflow: &'a str,
    execution: &'a str,
    manager: Option<&'a str>,
    key: Option<&'a str>,
    operation: &'a str,
    request: Value,
}
impl ManagerMutation {
    async fn publish(
        &self,
        ctx: &Context<'_>,
        op: Op<'_>,
        source: Option<(&str, bool)>,
    ) -> async_graphql::Result<String> {
        let p = principal(ctx, crate::Scope::Operate)?;
        let store = store(self.0.as_ref())?;
        let id = SessionId::new(op.execution).map_err(|_| missing())?;
        let (_, snapshot) = store
            .load_owned_snapshot(&id, p.id())
            .map_err(store_error)?
            .ok_or_else(missing)?;
        if snapshot.workflow_id.as_str() != op.workflow {
            return Err(missing());
        }
        if op.operation == "send"
            && ["actions", "attachments"].iter().any(|key| {
                op.request
                    .get(*key)
                    .is_some_and(|v| !v.is_null() && *v != json!([]))
            })
        {
            return Err(err(
                "INVALID_INPUT",
                "Actions and attachments require a validated workflow context",
            ));
        }
        let step = snapshot.current_step_id.clone().ok_or_else(missing)?;
        let origin = snapshot.executions.last().ok_or_else(missing)?;
        let communication_id = CommunicationId::new(format!("manager-{}", uuid::Uuid::new_v4()))
            .map_err(|_| missing())?;
        let message = WorkflowMessage {
            communication_id,
            from_step_id: origin.step_id.clone(),
            to_step_id: step,
            source_step_execution_id: origin.execution_id.clone(),
            lifecycle_status: MessageLifecycleStatus::Delivered,
            delivery_kind: MessageDeliveryKind::Direct,
            payload: op.request.clone(),
            created_order: snapshot
                .messages
                .iter()
                .map(|m| m.created_order)
                .max()
                .unwrap_or(0)
                .saturating_add(1),
            created_at: noko_clock::SystemClock.now(),
            transition_condition: None,
        };
        let publication = ManagerPublication {
            owner: p.id(),
            workflow_id: op.workflow,
            expected: &snapshot,
            operation: op.operation,
            idempotency_key: op.key,
            manager_session_id: op.manager,
            request: &op.request,
            message: &message,
        };
        let receipt = if let Some((source, failed)) = source {
            store.requeue_manager_communication(&publication, source, failed)
        } else {
            store.publish_manager_message(&publication)
        }
        .map_err(store_error)?;
        if let Err(error) = self
            .0
            .resume_session(
                p,
                ResumeSessionInput {
                    workflow_id: op.workflow.into(),
                    session_id: op.execution.into(),
                    manager_session_id: None,
                },
            )
            .await
        {
            store
                .record_manager_delivery_failure(&id, p.id(), &receipt.communication_id)
                .map_err(store_error)?;
            return Err(err(
                &error.code,
                &format!(
                    "Message persisted but continuation failed: {}",
                    error.message
                ),
            ));
        }
        Ok(receipt.communication_id)
    }
}
#[Object]
impl ManagerMutation {
    async fn send_manager_message(
        &self,
        ctx: &Context<'_>,
        input: SendManagerMessageInput,
    ) -> async_graphql::Result<SendManagerMessagePayload> {
        let request = json!({"message":input.message,"actions":input.actions.map(|v|v.0),"attachments":input.attachments.map(|v|v.0),"managerSessionId":input.manager_session_id,"managerNodeExecId":input.manager_node_exec_id});
        let id = self
            .publish(
                ctx,
                Op {
                    workflow: &input.workflow_id,
                    execution: &input.workflow_execution_id,
                    manager: input.manager_session_id.as_deref(),
                    key: input.idempotency_key.as_deref(),
                    operation: "send",
                    request,
                },
                None,
            )
            .await?;
        Ok(SendManagerMessagePayload {
            accepted: true,
            manager_message_id: id.clone(),
            parsed_intent: vec![],
            created_communication_ids: vec![id],
            queued_node_ids: vec![],
            rejection_reason: None,
            workflow_id: input.workflow_id,
            workflow_execution_id: input.workflow_execution_id,
            manager_session_id: input.manager_session_id.unwrap_or_default(),
        })
    }
    async fn replay_communication(
        &self,
        ctx: &Context<'_>,
        input: ReplayCommunicationInput,
    ) -> async_graphql::Result<ReplayCommunicationPayload> {
        let request = json!({"communicationId":input.communication_id,"reason":input.reason,"managerSessionId":input.manager_session_id});
        let id = self
            .publish(
                ctx,
                Op {
                    workflow: &input.workflow_id,
                    execution: &input.workflow_execution_id,
                    manager: input.manager_session_id.as_deref(),
                    key: input.idempotency_key.as_deref(),
                    operation: "replay",
                    request,
                },
                Some((&input.communication_id, false)),
            )
            .await?;
        Ok(ReplayCommunicationPayload {
            source_communication_id: input.communication_id,
            workflow_execution_id: input.workflow_execution_id,
            replayed_communication_id: id,
            status: "queued".into(),
        })
    }
    async fn retry_communication_delivery(
        &self,
        ctx: &Context<'_>,
        input: RetryCommunicationDeliveryInput,
    ) -> async_graphql::Result<RetryCommunicationDeliveryPayload> {
        let request = json!({"communicationId":input.communication_id,"reason":input.reason,"managerSessionId":input.manager_session_id});
        let id = self
            .publish(
                ctx,
                Op {
                    workflow: &input.workflow_id,
                    execution: &input.workflow_execution_id,
                    manager: input.manager_session_id.as_deref(),
                    key: input.idempotency_key.as_deref(),
                    operation: "retry",
                    request,
                },
                Some((&input.communication_id, true)),
            )
            .await?;
        Ok(RetryCommunicationDeliveryPayload {
            communication_id: input.communication_id,
            active_delivery_attempt_id: id,
            status: "queued".into(),
        })
    }
}
