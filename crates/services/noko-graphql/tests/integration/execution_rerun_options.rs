use async_graphql::async_trait::async_trait;
use noko_graphql::{
    Scope,
    execution::{
        ContinueSessionInput, ControlPlaneResult, ExecuteWorkflowInput, ExecuteWorkflowPayload,
        ExecutionPrincipal, ExecutionProvider, ExecutionRejection, RerunSessionInput,
        RerunSessionOptionsInput, ResumeSessionInput, SessionMutationPayload, StopSessionInput,
        WorkflowExecutionSummary,
    },
};

struct LegacyProvider;
fn delegated() -> ExecutionRejection {
    ExecutionRejection {
        code: "DELEGATED".into(),
        message: "legacy method called".into(),
    }
}
#[async_trait]
impl ExecutionProvider for LegacyProvider {
    async fn workflow_execution(
        &self,
        _: &ExecutionPrincipal,
        _: &str,
    ) -> Result<Option<WorkflowExecutionSummary>, ExecutionRejection> {
        unreachable!()
    }
    async fn execute_workflow(
        &self,
        _: &ExecutionPrincipal,
        _: ExecuteWorkflowInput,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        unreachable!()
    }
    async fn rerun_session(
        &self,
        _: &ExecutionPrincipal,
        _: RerunSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        Err(delegated())
    }
    async fn resume_session(
        &self,
        _: &ExecutionPrincipal,
        _: ResumeSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        unreachable!()
    }
    async fn stop_session(
        &self,
        _: &ExecutionPrincipal,
        _: StopSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        unreachable!()
    }
    async fn continue_session(
        &self,
        _: &ExecutionPrincipal,
        _: ContinueSessionInput,
    ) -> Result<ControlPlaneResult, ExecutionRejection> {
        unreachable!()
    }
}
fn request() -> RerunSessionInput {
    RerunSessionInput {
        workflow_id: "workflow".into(),
        session_id: "session".into(),
        step_id: "step".into(),
        manager_session_id: None,
    }
}
#[tokio::test]
async fn rerun_options_rejected_by_default_provider_impl() {
    let principal = ExecutionPrincipal::for_test("owner", Scope::Operate, true);
    let provider = LegacyProvider;
    for options in [
        RerunSessionOptionsInput {
            preserve_history: Some(true),
            max_steps: None,
        },
        RerunSessionOptionsInput {
            preserve_history: None,
            max_steps: Some(5),
        },
    ] {
        let error = provider
            .rerun_session_with_options(&principal, request(), options)
            .await
            .err()
            .unwrap();
        assert_eq!(error.code, "UNSUPPORTED_OVERRIDE");
    }
    let error = provider
        .rerun_session_with_options(&principal, request(), RerunSessionOptionsInput::default())
        .await
        .err()
        .unwrap();
    assert_eq!(error.code, "DELEGATED");
}
