//! Notify the serve monitor supervisor when a recovery is admitted.
use std::sync::Arc;

use async_graphql::async_trait::async_trait;
use noko_graphql::execution::{
    ContinueSessionInput, ControlPlaneResult, ExecuteWorkflowInput, ExecuteWorkflowOptionsInput,
    ExecuteWorkflowPayload, ExecutionPrincipal, ExecutionProvider, ExecutionRejection,
    LaunchControls, RerunSessionInput, RerunSessionOptionsInput, ResumeSessionInput,
    ResumeSessionOptionsInput, SessionMutationPayload, SqliteExecutionProvider, StopSessionInput,
    WorkflowExecutionSummary,
};
use tokio::sync::{mpsc, oneshot};

pub(crate) struct ResumeNotifier {
    inner: Arc<SqliteExecutionProvider>,
    sender: mpsc::UnboundedSender<String>,
}

impl ResumeNotifier {
    pub(in crate::composition::serve) fn new(
        inner: Arc<SqliteExecutionProvider>,
        sender: mpsc::UnboundedSender<String>,
        _redactor: noko_redact::Redactor,
    ) -> Self {
        Self { inner, sender }
    }
    fn system_principal(
        &self,
        session_id: &str,
        owner: &str,
    ) -> Result<ExecutionPrincipal, ExecutionRejection> {
        let id = noko_session::SessionId::new(session_id).map_err(|_| denied())?;
        let store = self.inner.manager_store().ok_or_else(denied)?;
        if !store.is_serve_admitted(&id).map_err(|_| denied())?
            || store
                .try_load_owned_snapshot(&id, owner)
                .map_err(|_| denied())?
                .is_none()
        {
            return Err(denied());
        }
        Ok(ExecutionPrincipal::serve_system_owner(owner))
    }

    pub(super) async fn stop_as_owner(
        &self,
        session_id: &str,
        workflow_id: &str,
        owner: &str,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        let principal = self.system_principal(session_id, owner)?;
        self.inner
            .stop_session(
                &principal,
                StopSessionInput {
                    workflow_id: workflow_id.to_owned(),
                    session_id: session_id.to_owned(),
                    reason: None,
                    manager_session_id: None,
                },
            )
            .await
    }

    pub(super) async fn resume_as_owner(
        &self,
        session_id: &str,
        workflow_id: &str,
        owner: &str,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        let principal = self.system_principal(session_id, owner)?;
        self.resume_session(
            &principal,
            ResumeSessionInput {
                workflow_id: workflow_id.to_owned(),
                session_id: session_id.to_owned(),
                manager_session_id: None,
            },
        )
        .await
    }

    pub(super) async fn restart_as_owner(
        &self,
        session_id: &str,
        workflow_id: &str,
        step_id: &str,
        owner: &str,
        epoch: i64,
        handover: String,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        let principal = self.system_principal(session_id, owner)?;
        self.inner
            .rerun_for_monitor(
                &principal,
                RerunSessionInput {
                    workflow_id: workflow_id.to_owned(),
                    session_id: session_id.to_owned(),
                    step_id: step_id.to_owned(),
                    manager_session_id: None,
                },
                epoch,
                handover,
            )
            .await
    }
}

fn denied() -> ExecutionRejection {
    ExecutionRejection {
        code: "SESSION_NOT_AVAILABLE".into(),
        message: "Session is not available".into(),
    }
}

#[async_trait]
impl ExecutionProvider for ResumeNotifier {
    fn manager_store(&self) -> Option<Arc<noko_store_sqlite::SqliteStore>> {
        self.inner.manager_store()
    }
    async fn workflow_execution(
        &self,
        principal: &ExecutionPrincipal,
        id: &str,
    ) -> Result<Option<WorkflowExecutionSummary>, ExecutionRejection> {
        self.inner.workflow_execution(principal, id).await
    }
    async fn execute_workflow(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        self.execute_workflow_with_options(principal, input, ExecuteWorkflowOptionsInput::default())
            .await
    }
    async fn execute_workflow_with_options(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
        options: ExecuteWorkflowOptionsInput,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        self.inner
            .execute_serve_workflow_with_options(
                principal,
                input,
                options,
                LaunchControls::default(),
            )
            .await
    }
    async fn rerun_session(
        &self,
        principal: &ExecutionPrincipal,
        input: RerunSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.inner
            .rerun_for_serve(principal, input, RerunSessionOptionsInput::default())
            .await
    }
    async fn rerun_session_with_options(
        &self,
        principal: &ExecutionPrincipal,
        input: RerunSessionInput,
        options: RerunSessionOptionsInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.inner.rerun_for_serve(principal, input, options).await
    }
    async fn resume_session(
        &self,
        principal: &ExecutionPrincipal,
        input: ResumeSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.resume_session_with_options(principal, input, Default::default())
            .await
    }
    async fn resume_session_with_options(
        &self,
        principal: &ExecutionPrincipal,
        input: ResumeSessionInput,
        options: ResumeSessionOptionsInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        let (started_tx, started_rx) = oneshot::channel();
        let resume = self.inner.resume_with_options_controlled(
            principal,
            input,
            options,
            LaunchControls {
                session_started: Some(started_tx),
                ..Default::default()
            },
        );
        notify_started(&self.sender, started_rx, resume).await
    }
    async fn stop_session(
        &self,
        principal: &ExecutionPrincipal,
        input: StopSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.inner.stop_session(principal, input).await
    }
    async fn continue_session(
        &self,
        principal: &ExecutionPrincipal,
        input: ContinueSessionInput,
    ) -> Result<ControlPlaneResult, ExecutionRejection> {
        self.inner.continue_session(principal, input).await
    }
}

async fn notify_started<T>(
    sender: &mpsc::UnboundedSender<String>,
    mut started: oneshot::Receiver<String>,
    resume: impl std::future::Future<Output = T>,
) -> T {
    tokio::pin!(resume);
    tokio::select! {
        result = &mut resume => {
            if let Ok(id) = started.try_recv() {
                let _ = sender.send(id);
            }
            result
        },
        notification = &mut started => {
            if let Ok(id) = notification {
                let _ = sender.send(id);
            }
            resume.await
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn admission_notifies_before_resume_finishes() {
        let (events, mut received) = mpsc::unbounded_channel();
        let (started, notification) = oneshot::channel();
        let (finish, completion) = oneshot::channel();
        let operation = notify_started(&events, notification, async move {
            started.send("session-1".into()).unwrap();
            completion.await.unwrap()
        });
        tokio::pin!(operation);
        tokio::select! {
            result = &mut operation => panic!("finished prematurely: {result}"),
            id = received.recv() => assert_eq!(id.as_deref(), Some("session-1")),
        }
        finish.send(42).unwrap();
        assert_eq!(operation.await, 42);
    }

    #[tokio::test]
    async fn rejected_resume_does_not_notify() {
        let (events, mut received) = mpsc::unbounded_channel();
        let (started, notification) = oneshot::channel::<String>();
        let result = notify_started(&events, notification, async move {
            drop(started);
            Err::<(), _>("rejected")
        })
        .await;
        assert_eq!(result, Err("rejected"));
        assert!(received.try_recv().is_err());
    }
}

#[cfg(all(test, unix))]
#[path = "monitor_resume_tests.rs"]
mod integration_tests;
