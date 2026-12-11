//! The gated claim delegates Git lineage to its claim and fails closed.
use super::*;
use crate::handover::{
    HandoverPlacement, HandoverPrincipalPolicy, HandoverRuntimeBinding, RuntimeHandoverHost,
};
use noko_clock::{Clock, SystemClock};
use noko_session::{ExecutionId, ExecutionStatus, GitRoute, SessionStore, StepExecution};
use noko_store_sqlite::{SqliteStore, attempt_proof, schema};
use noko_workflow::model::{NodeId, StepId, WorkflowId};
use serde_json::json;
use std::{num::NonZeroUsize, os::unix::fs::PermissionsExt};
use tokio_util::sync::CancellationToken;

#[test]
fn gated_claim_delegates_git_lineage_and_fails_closed() -> Result<(), Box<dyn std::error::Error>> {
    let root = tempfile::tempdir()?;
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))?;
    let store = SqliteStore::from_database(schema::open(&root.path().canonicalize()?)?);
    let session = SessionId::new("session")?;
    let execution = ExecutionId::new("execution")?;
    let now = SystemClock.now();
    let created = SessionSnapshot {
        session_id: session.clone(),
        root_session_id: session.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow")?,
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let mut running = created.clone();
    running.status = SessionStatus::Running;
    running.current_step_id = Some(StepId::new("step")?);
    running.executions.push(StepExecution {
        execution_id: execution.clone(),
        step_id: StepId::new("step")?,
        node_id: NodeId::new("node")?,
        attempt: 1,
        status: ExecutionStatus::Running,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: json!({}),
        accepted_output: None,
        output_digest: None,
        started_at: now,
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: json!({}),
    });
    attempt_proof::create_claimed(&store, &created, "owner", "workflow", &json!({}), "g1")?;
    attempt_proof::transfer(&store, &created, &running, "owner", "g1", &execution)?;
    let running = store.load(&session)?;

    let host = RuntimeHandoverHost::new(
        vec![HandoverPrincipalPolicy {
            principal_id: "actor".into(),
            tasks: ["task".to_owned()].into_iter().collect(),
            placement: HandoverPlacement {
                host_id: "host".into(),
                traits: vec![],
                backend: None,
                model: None,
            },
        }],
        NonZeroUsize::MIN,
        NonZeroUsize::MIN,
    )
    .map_err(|code| format!("{code:?}"))?;
    let binding = HandoverRuntimeBinding {
        task_id: "task".into(),
        attempt_id: "attempt".into(),
        session_id: "session".into(),
        fence: 1,
        host_id: "host".into(),
    };
    let attempt = host
        .register(binding.clone())
        .map_err(|code| format!("{code:?}"))?;
    let claim = GatedClaim {
        store: &store,
        attempt: &attempt,
        binding: &binding,
        owner: "owner",
        generation: "g1",
        child: None,
    };
    let request = GitAttemptRequest {
        session_id: session.clone(),
        execution_id: execution,
        workflow_id: "workflow".into(),
        step_id: "step".into(),
        node_id: "node".into(),
        route: GitRoute::Commit,
        capability_digest: "a".repeat(64),
    };

    // The runtime gate refuses an attempt that has not started.
    assert!(claim.stage_git_attempt(&request).is_err());
    attempt
        .start(&binding, CancellationToken::new())
        .map_err(|code| format!("{code:?}"))?;
    let mut foreign = request.clone();
    foreign.session_id = SessionId::new("other")?;
    assert!(claim.stage_git_attempt(&foreign).is_err());
    assert!(
        claim
            .git_finalization_receipts(&foreign.session_id)
            .is_err()
    );
    assert!(store.staged_git_attempt(&request, "owner").is_err());

    let record = claim.stage_git_attempt(&request)?;
    assert_eq!(store.staged_git_attempt(&request, "owner")?, record);
    assert!(claim.git_finalization_receipts(&session)?.is_empty());

    store.immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &session))?;
    let mut next = running.clone();
    next.executions[0].status = ExecutionStatus::Failed;
    assert!(
        claim
            .settle_git_attempt(&record, &running, &next, &GitDisposition::NoEffect)
            .is_err()
    );
    assert!(claim.stage_git_attempt(&request).is_err());
    assert_eq!(store.load(&session)?, running);
    Ok(())
}
