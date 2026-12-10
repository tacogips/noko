use super::*;

impl WorkflowRunner {
    /// Execute an atomically admitted fresh snapshot under its durable claim.
    pub async fn run_sequential_claimed_fresh(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        snapshot: SessionSnapshot,
        runtime: &SequentialRun<'_>,
        publisher: &dyn noko_session::ReviewPublisher,
        claim: &dyn noko_session::ClaimedSessionStore,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_claimed_fresh_inner(
            request, validation, snapshot, runtime, publisher, claim, None,
        )
        .await
    }

    /// Execute a claimed fresh session with an atomic trusted suspension boundary.
    /// The boundary must release the exact claim generation in the same transaction
    /// that stages the suspended snapshot, and must leave it intact on failure.
    #[allow(clippy::too_many_arguments)]
    pub async fn run_sequential_claimed_fresh_suspendable(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        snapshot: SessionSnapshot,
        runtime: &SequentialRun<'_>,
        publisher: &dyn noko_session::ReviewPublisher,
        claim: &dyn noko_session::ClaimedSessionStore,
        boundary: &dyn SuspensionBoundary,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_claimed_fresh_inner(
            request,
            validation,
            snapshot,
            runtime,
            publisher,
            claim,
            Some(boundary),
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_claimed_fresh_inner(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        snapshot: SessionSnapshot,
        runtime: &SequentialRun<'_>,
        publisher: &dyn noko_session::ReviewPublisher,
        claim: &dyn noko_session::ClaimedSessionStore,
        boundary: Option<&dyn SuspensionBoundary>,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        if !request.fresh
            || request.resume
            || request.rerun
            || snapshot.status != SessionStatus::Created
            || runtime.store.load(&snapshot.session_id)? != snapshot
        {
            return Err(SequentialRunError::InvalidSession);
        }
        let workflow = serde_json::to_value(request.definition.authored()).ok();
        let payloads = serde_json::to_value(request.payloads).ok();
        let validated = self.prepare(request, validation)?;
        validate_timeout_routes(
            &validated.workflow,
            payloads.as_ref(),
            runtime.default_step_timeout_ms,
            runtime.driver,
        )?;
        crate::runner::fanout::external::admit_entry(self, &validated.workflow, runtime)?;
        if snapshot.workflow_id != validated.workflow.definition.authored().id
            || snapshot.current_step_id
                != resolve_entry_step(&validated.workflow, &snapshot.metadata)?
                    .or_else(|| validated.workflow.steps.first().map(|s| s.step.id.clone()))
            || !snapshot.executions.is_empty()
            || !snapshot.messages.is_empty()
        {
            return Err(SequentialRunError::InvalidSession);
        }
        self.run_validated_snapshot(
            validated,
            snapshot,
            runtime,
            workflow.zip(payloads),
            RunCapabilities {
                publisher: Some(publisher),
                claim: Some(claim),
                boundary,
                stop_before: None,
                changes: None,
            },
            runtime.store.execution_persistence(),
        )
        .await
    }
    /// Resume a claimed session with an atomic trusted suspension boundary.
    /// The boundary must release the exact claim generation in the same transaction
    /// that stages the suspended snapshot, and must leave it intact on failure.
    #[allow(clippy::too_many_arguments)]
    pub async fn run_sequential_claimed_suspendable(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        publisher: &dyn noko_session::ReviewPublisher,
        claim: &dyn noko_session::ClaimedSessionStore,
        boundary: &dyn SuspensionBoundary,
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
                boundary: Some(boundary),
                stop_before: None,
                changes: None,
            },
        )
        .await
    }
}
