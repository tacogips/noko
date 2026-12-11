//! Trusted persistence of a handover at a drained step boundary.

use noko_session::{SessionSnapshot, StoreError};

/// Atomically verify the pending request and persist the exact suspended continuation.
/// Return false when no matching request exists. Implementations must fence the
/// request and persistence against the authoritative attempt ownership.
pub trait SuspensionBoundary: Send + Sync {
    fn suspend(
        &self,
        expected: &SessionSnapshot,
        suspended: &SessionSnapshot,
    ) -> Result<bool, StoreError>;

    /// Revalidate the successor's authorization and atomically create its first snapshot.
    /// The admission must reject an existing session and commit before dispatch.
    fn admit_continuation(&self, _snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        Err(StoreError::Backend(
            "continuation admission unsupported".into(),
        ))
    }
}

use super::*;

impl WorkflowRunner {
    /// Execute with a trusted, durable handover boundary.
    pub async fn run_sequential_published_suspendable(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        publisher: &dyn noko_session::ReviewPublisher,
        boundary: &dyn SuspensionBoundary,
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
                claim: None,
                boundary: Some(boundary),
                stop_before: None,
                changes: None,
            },
        )
        .await
    }
}

/// State admitted by the host from a verified and fenced handover packet.
pub struct InitialContinuation {
    pub step_id: StepId,
    pub variables: Value,
    pub metadata: Value,
}

/// Trusted handover state and optional subsequent suspension capability.
pub struct ContinuationRun<'a> {
    pub initial: &'a InitialContinuation,
    pub boundary: Option<&'a dyn SuspensionBoundary>,
}

impl WorkflowRunner {
    /// Start a successor at a host-verified handover continuation.
    /// The caller must authenticate the packet and successor attempt before calling.
    pub async fn run_sequential_published_continuation(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        publisher: &dyn noko_session::ReviewPublisher,
        continuation: ContinuationRun<'_>,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_continuation_inner(
            request,
            validation,
            session_id,
            runtime,
            publisher,
            continuation,
            None,
        )
        .await
    }

    /// Start a successor from a verified packet under an atomically admitted claim.
    /// The boundary must create the snapshot and claim in one transaction before returning.
    #[allow(clippy::too_many_arguments)]
    pub async fn run_sequential_claimed_continuation(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        publisher: &dyn noko_session::ReviewPublisher,
        continuation: ContinuationRun<'_>,
        claim: &dyn noko_session::ClaimedSessionStore,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_continuation_inner(
            request,
            validation,
            session_id,
            runtime,
            publisher,
            continuation,
            Some(claim),
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_continuation_inner(
        &self,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        session_id: SessionId,
        runtime: &SequentialRun<'_>,
        publisher: &dyn noko_session::ReviewPublisher,
        continuation: ContinuationRun<'_>,
        claim: Option<&dyn noko_session::ClaimedSessionStore>,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        if request.resume
            || request.rerun
            || !continuation.initial.variables.is_object()
            || !continuation.initial.metadata.is_object()
        {
            return Err(SequentialRunError::InvalidSession);
        }
        match runtime.store.load(&session_id) {
            Ok(_) => return Err(SequentialRunError::SessionExists),
            Err(StoreError::NotFound) => (),
            Err(error) => return Err(error.into()),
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
        if !validated
            .workflow
            .steps
            .iter()
            .any(|step| step.step.id == continuation.initial.step_id)
        {
            return Err(SequentialRunError::InvalidSession);
        }
        let now = runtime.clock.now();
        let snapshot = SessionSnapshot {
            session_id: session_id.clone(),
            root_session_id: session_id,
            parent_session_id: None,
            workflow_id: validated.workflow.definition.authored().id.clone(),
            status: SessionStatus::Created,
            failure_kind: None,
            current_step_id: Some(continuation.initial.step_id.clone()),
            created_at: now,
            updated_at: now,
            executions: Vec::new(),
            messages: Vec::new(),
            variables: continuation.initial.variables.clone(),
            recovery_lineage: None,
            metadata: continuation.initial.metadata.clone(),
        };
        continuation
            .boundary
            .ok_or_else(|| StoreError::Backend("continuation admission required".into()))?
            .admit_continuation(&snapshot)?;
        self.run_validated_snapshot(
            validated,
            snapshot,
            runtime,
            workflow.zip(payloads),
            RunCapabilities {
                publisher: Some(publisher),
                claim,
                boundary: continuation.boundary,
                stop_before: None,
                changes: None,
            },
            runtime.store.execution_persistence(),
        )
        .await
    }
}

#[derive(Default)]
pub(super) struct RunCapabilities<'a> {
    pub(super) publisher: Option<&'a dyn noko_session::ReviewPublisher>,
    pub(super) claim: Option<&'a dyn noko_session::ClaimedSessionStore>,
    pub(super) boundary: Option<&'a dyn SuspensionBoundary>,
    pub(super) stop_before: Option<&'a StepId>,
    /// Change tracking of the fanout branch this run belongs to.
    pub(super) changes: Option<&'a super::change_tracking::BranchChanges>,
}

pub(super) fn at_boundary(
    boundary: Option<&dyn SuspensionBoundary>,
    snapshot: &SessionSnapshot,
    step_id: &StepId,
    drained: bool,
    runtime: &SequentialRun<'_>,
) -> Result<Option<SessionSnapshot>, StoreError> {
    if !drained
        || !matches!(
            crate::stall::resume::select_resume_action(&snapshot.executions, step_id),
            crate::stall::resume::ResumeAction::Ordinary
        )
    {
        return Ok(None);
    }
    let Some(boundary) = boundary else {
        return Ok(None);
    };
    let mut suspended = snapshot.clone();
    suspended.status = SessionStatus::Suspended;
    suspended.failure_kind = None;
    suspended.updated_at = runtime.clock.now();
    if !boundary.suspend(snapshot, &suspended)? {
        return Ok(None);
    }
    for observer in runtime.observers {
        observer.on_end(&RunEvent::Handover);
    }
    Ok(Some(suspended))
}
