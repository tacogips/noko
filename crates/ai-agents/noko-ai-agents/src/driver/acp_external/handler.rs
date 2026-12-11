use super::*;
use noko_acp::conn::{AdmissionFuture, ConnHandler, Disposition, NotificationFuture};

pub(super) struct Handler {
    pub(super) updates: mpsc::Sender<Update>,
    pub(super) overflow: CancellationToken,
    pub(super) prompt_finished: Arc<AtomicBool>,
    pub(super) state: Arc<Mutex<RequestState>>,
    pub(super) client: Arc<dyn ClientHandle>,
    pub(super) permission_mode: crate::core::PermissionMode,
    pub(super) shell_readonly: bool,
    pub(super) session_id: Arc<Mutex<String>>,
}

pub(super) fn readonly_permission(params: &Value) -> bool {
    matches!(
        params.pointer("/toolCall/kind").and_then(Value::as_str),
        Some("read" | "search" | "execute")
    )
}

impl ConnHandler for Handler {
    fn on_request<'a>(
        &'a self,
        id: &'a RequestId,
        method: &'a str,
        params: Value,
        cancel: CancellationToken,
    ) -> AdmissionFuture<'a> {
        Box::pin(async move {
            if method == "session/request_permission" {
                let valid_session = self.session_id.lock().ok().is_some_and(|id| {
                    !id.is_empty()
                        && params.get("sessionId").and_then(Value::as_str) == Some(id.as_str())
                });
                let active = self
                    .state
                    .lock()
                    .ok()
                    .is_some_and(|state| state.prompt_id.is_some())
                    && !self.prompt_finished.load(Ordering::Acquire);
                let allowed = self.permission_mode == crate::core::PermissionMode::Ask
                    && valid_session
                    && active
                    && (!self.shell_readonly || readonly_permission(&params));
                let client = self.client.clone();
                let updates = self.updates.clone();
                let overflow = self.overflow.clone();
                let request_id = serde_json::to_value(id).unwrap_or(Value::Null);
                Disposition::Run(Box::pin(async move {
                    let response = if allowed {
                        opencode::permission(&client, params.clone(), cancel).await
                    } else {
                        json!({"outcome": {"outcome": "cancelled"}})
                    };
                    let selected = response
                        .pointer("/outcome/optionId")
                        .and_then(Value::as_str);
                    let rejected = selected.is_none()
                        || params
                            .get("options")
                            .and_then(Value::as_array)
                            .is_some_and(|options| {
                                options.iter().any(|option| {
                                    option.get("optionId").and_then(Value::as_str) == selected
                                        && matches!(
                                            option.get("kind").and_then(Value::as_str),
                                            Some("reject_once" | "reject_always")
                                        )
                                })
                            });
                    if active && valid_session && rejected {
                        let tool_name = params
                            .pointer("/toolCall/kind")
                            .and_then(Value::as_str)
                            .filter(|kind| {
                                matches!(
                                    *kind,
                                    "read"
                                        | "edit"
                                        | "delete"
                                        | "move"
                                        | "search"
                                        | "execute"
                                        | "think"
                                        | "fetch"
                                        | "switch_mode"
                                        | "other"
                                )
                            })
                            .unwrap_or("unknown")
                            .to_owned();
                        if updates
                            .try_send(Update::Denied {
                                tool_name,
                                request_id,
                            })
                            .is_err()
                        {
                            overflow.cancel();
                        }
                    }
                    Ok(response)
                }))
            } else if method == "session/request_question" {
                let valid_session = self.session_id.lock().ok().is_some_and(|id| {
                    !id.is_empty()
                        && params.get("sessionId").and_then(Value::as_str) == Some(id.as_str())
                });
                let active = self
                    .state
                    .lock()
                    .ok()
                    .is_some_and(|state| state.prompt_id.is_some())
                    && !self.prompt_finished.load(Ordering::Acquire);
                let prompt = params.get("prompt").and_then(Value::as_str);
                let options = params
                    .get("options")
                    .and_then(Value::as_array)
                    .map(|values| {
                        values
                            .iter()
                            .filter_map(Value::as_str)
                            .map(str::to_owned)
                            .collect()
                    })
                    .unwrap_or_default();
                if self.permission_mode == crate::core::PermissionMode::Ask
                    && valid_session
                    && active
                    && let Some(prompt) = prompt
                {
                    let client = self.client.clone();
                    let prompt = prompt.to_owned();
                    Disposition::Run(Box::pin(async move {
                        match client.request_question(cancel, prompt, options).await {
                            Some(answer) => Ok(json!({"answer": answer})),
                            None => Err(noko_acp::conn::HandlerError::Protocol(
                                noko_acp::wire::AcpError::new(
                                    noko_acp::wire::ErrorCode::RequestCancelled,
                                    "question cancelled",
                                ),
                            )),
                        }
                    }))
                } else {
                    Disposition::Reject(noko_acp::wire::AcpError::new(
                        noko_acp::wire::ErrorCode::InvalidParams,
                        "invalid question",
                    ))
                }
            } else {
                Disposition::Unhandled
            }
        })
    }
    fn on_notify<'a>(&'a self, method: &'a str, params: Value) -> NotificationFuture<'a> {
        Box::pin(async move {
            let prompt_started = self
                .state
                .lock()
                .map(|state| state.prompt_id.is_some())
                .unwrap_or(false);
            if method == "session/update"
                && prompt_started
                && !self.prompt_finished.load(Ordering::Acquire)
                && self.updates.try_send(Update::Notification(params)).is_err()
            {
                self.overflow.cancel();
            }
        })
    }
}
