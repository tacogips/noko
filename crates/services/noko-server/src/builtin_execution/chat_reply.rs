//! Host-bound, one-shot outbound chat delivery.
use super::invalid;
use noko_adapter::workflow_plugin::{BuiltinWorkflow, data::render_config};
use noko_graphql::execution::{ExecutionRejection, TrustedInboundEvent, TrustedInboundReply};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::json;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

/// One exact event's host-owned authority. Never construct from workflow data.
#[derive(Clone)]
pub struct ChatReplyAuthority {
    pub caller: String,
    pub tenant: String,
    pub scope: String,
    pub receipt: String,
    pub reply: TrustedInboundReply,
    pub connector: Arc<dyn OutboundConnector>,
}

/// An authenticated delivery request. Credentials remain inside the connector.
pub struct OutboundMessage {
    pub destination: String,
    pub capability: String,
    pub receipt: String,
    pub text: String,
}

/// Result of a single attempted delivery. Uncertain effects must not be retried.
pub enum OutboundResult {
    Delivered,
    Rejected,
    Uncertain,
}

/// Injectable authenticated transport; implementations must not expose credentials.
pub trait OutboundConnector: Send + Sync {
    fn send<'a>(&'a self, message: &'a OutboundMessage) -> AdapterFuture<'a, OutboundResult>;
}

fn identifier(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
}

pub(super) fn bind(
    grant: &ChatReplyAuthority,
    event: &TrustedInboundEvent,
    owner: &str,
    origin: &str,
    workflow: &WorkflowId,
    fallback: Arc<dyn BuiltinWorkflow>,
    persistence: (
        Arc<noko_store_sqlite::SqliteStore>,
        &noko_session::SessionId,
    ),
) -> Result<Arc<dyn BuiltinWorkflow>, ExecutionRejection> {
    if owner != event.caller
        || event.origin != origin
        || &event.workflow_id != workflow
        || grant.caller != event.caller
        || grant.tenant != event.tenant
        || grant.scope != event.scope
        || grant.receipt != event.receipt
        || event.reply.as_ref() != Some(&grant.reply)
        || !identifier(&grant.receipt)
        || !identifier(&grant.reply.destination)
        || !identifier(&grant.reply.capability)
    {
        return Err(invalid());
    }
    Ok(Arc::new(Reply {
        workflow: workflow.clone(),
        origin: origin.to_owned(),
        store: persistence.0,
        session: persistence.1.clone(),
        grant: grant.clone(),
        fallback,
        used: AtomicBool::new(false),
    }))
}
struct Reply {
    workflow: WorkflowId,
    origin: String,
    store: Arc<noko_store_sqlite::SqliteStore>,
    session: noko_session::SessionId,
    grant: ChatReplyAuthority,
    fallback: Arc<dyn BuiltinWorkflow>,
    used: AtomicBool,
}
fn denied() -> AdapterError {
    AdapterError("invalid or unauthorized chat reply".into())
}
impl BuiltinWorkflow for Reply {
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id == "noko/chat-reply-worker" {
            return Box::pin(async { Err(denied()) });
        }
        self.fallback.execute(id, request)
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow: &'a WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        if id != "noko/chat-reply-worker" {
            return self
                .fallback
                .execute_for_workflow(id, request, authored, workflow);
        }
        Box::pin(async move {
            if workflow != &self.workflow
                || request.cancel.is_cancelled()
                || !identifier(&request.operation_id)
                || authored.version.is_some_and(|v| v != "1")
            {
                return Err(denied());
            }
            let raw = authored.config.ok_or_else(denied)?;
            if raw.keys().any(|k| k != "textTemplate") {
                return Err(denied());
            }
            let input = json!({"inbox":{"latest":{"output":{"payload":request.input}}}, "input":request.input});
            let config = render_config(id, raw, &input).map_err(|_| denied())?;
            let rendered = config
                .get("textTemplate")
                .and_then(|v| v.as_str())
                .ok_or_else(denied)?;
            let text = if rendered.trim().is_empty() {
                [
                    request.input.get("replyText"),
                    request.input.get("text"),
                    request.input.pointer("/payload/replyText"),
                    request.input.pointer("/payload/text"),
                ]
                .into_iter()
                .flatten()
                .filter_map(|v| v.as_str())
                .find(|s| !s.trim().is_empty())
                .ok_or_else(denied)?
            } else {
                rendered
            };
            if text.len() > 4096 {
                return Err(denied());
            }
            // Claim before dispatch, including uncertain outcomes and connector errors.
            if self.used.swap(true, Ordering::AcqRel) {
                return Err(denied());
            }
            // Persist uncertainty before the external call: a crash in the connector
            // must never make a potentially delivered reply eligible for pruning.
            self.store
                .mark_inbound_receipt_dispatch_started(
                    &self.origin,
                    self.workflow.as_str(),
                    &self.grant.receipt,
                    self.session.as_str(),
                )
                .map_err(|_| denied())?;
            let message = OutboundMessage {
                destination: self.grant.reply.destination.clone(),
                capability: self.grant.reply.capability.clone(),
                receipt: self.grant.receipt.clone(),
                text: text.to_owned(),
            };
            match self.grant.connector.send(&message).await {
                Ok(OutboundResult::Delivered) => {
                    // A failed persistence leaves the receipt retained indefinitely; it
                    // must never turn a confirmed delivery into a retryable dispatch.
                    let _ = self.store.mark_inbound_receipt_delivered(
                        &self.origin,
                        self.workflow.as_str(),
                        &self.grant.receipt,
                        self.session.as_str(),
                    );
                    let mut when = serde_json::Map::new();
                    if let Some(input) = request.input.as_object() {
                        for (key, value) in input {
                            if value.is_boolean() {
                                when.insert(key.clone(), value.clone());
                            }
                        }
                    }
                    when.insert("always".into(), json!(true));
                    Ok(NodeOutcome {
                        output: json!({"when":when,"payload":{"status":"ok","addon":"noko/chat-reply-worker","text":text,"replyText":text,"always":true}}),
                    })
                }
                Ok(OutboundResult::Rejected) => {
                    let _ = self.store.mark_inbound_receipt_rejected(
                        &self.origin,
                        self.workflow.as_str(),
                        &self.grant.receipt,
                        self.session.as_str(),
                    );
                    Err(denied())
                }
                Ok(OutboundResult::Uncertain) | Err(_) => Err(denied()),
            }
        })
    }
}
