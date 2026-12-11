//! Public sequential execution entry points.
use super::*;

impl WorkflowRunner {
    /// Execute a fresh or resumed run through injected step hooks. Rerun history and
    /// concrete node, memory and watchdog integration are not supplied by this seam.
    pub async fn run_sequential(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_sequential_with_initial_state(
            request,
            validation,
            session_id,
            runtime,
            Value::Object(Default::default()),
            Value::Object(Default::default()),
        )
        .await
    }
    /// Execute with initial variables and host metadata persisted before dispatch.
    /// Existing persisted values are used on resume.
    pub async fn run_sequential_with_initial_state(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        variables: Value,
        metadata: Value,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_with_initial_state_inner(
            request,
            validation,
            session_id,
            runtime,
            (variables, metadata),
            RunCapabilities::default(),
        )
        .await
    }
    /// Execute with an explicit trusted review-publication capability.
    pub async fn run_sequential_published(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        publisher: &dyn noko_session::ReviewPublisher,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_with_initial_state_inner(
            request,
            validation,
            session_id,
            runtime,
            (
                Value::Object(Default::default()),
                Value::Object(Default::default()),
            ),
            RunCapabilities {
                publisher: Some(publisher),
                ..Default::default()
            },
        )
        .await
    }
    /// Execute with initial state and an explicit trusted review-publication capability.
    pub async fn run_sequential_with_initial_state_published(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        initial: (Value, Value),
        publisher: &dyn noko_session::ReviewPublisher,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_with_initial_state_inner(
            request,
            validation,
            session_id,
            runtime,
            initial,
            RunCapabilities {
                publisher: Some(publisher),
                ..Default::default()
            },
        )
        .await
    }
    /// Resume under an explicitly admitted generation-fenced capability.
    pub async fn run_sequential_claimed(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        publisher: &dyn noko_session::ReviewPublisher,
        claim: &dyn noko_session::ClaimedSessionStore,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        if !request.resume || request.fresh || request.rerun {
            return Err(SequentialRunError::InvalidSession);
        }
        self.run_with_initial_state_inner(
            request,
            validation,
            session_id,
            runtime,
            (
                Value::Object(Default::default()),
                Value::Object(Default::default()),
            ),
            RunCapabilities {
                publisher: Some(publisher),
                claim: Some(claim),
                boundary: None,
                stop_before: None,
                changes: None,
            },
        )
        .await
    }
}
