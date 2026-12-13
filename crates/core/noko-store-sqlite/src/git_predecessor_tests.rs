use super::*;
use noko_session::{
    CommunicationId, GitCommitPredecessorRequest, GitRoute, MessageDeliveryKind,
    MessageLifecycleStatus, WorkflowMessage,
};
use noko_sqlitex::turso::params;

#[test]
fn exact_commit_delivery_is_bound_to_active_transport_and_sealed_settlement() {
    let mut db = crate::test_db::TestDb::open_in_memory().unwrap();
    schemas(&db);
    let (snap, commit) = fixture();
    let t = db.transaction().unwrap();
    let tx = Tx::new(&t);
    session::create_owned(&tx, &snap, "owner", "workflow").unwrap();
    let record = stage(&tx, &commit, "owner").unwrap();
    let receipt = GitFinalizationReceipt {
        route: GitRoute::Commit,
        journal_key: "journal".into(),
        journal_digest: "c".repeat(64),
        operation_token: "private".into(),
        candidate: "candidate".into(),
        branch: "branch".into(),
        remote_ref: None,
        already_committed: false,
        binding_execution_id: Some(commit.execution_id.clone()),
    };
    let mut staged = snap.clone();
    staged.executions[0].accepted_output = Some(serde_json::json!({"ok": true}));
    staged.executions[0].set_pending_route_publication(serde_json::json!({"ready":true}));
    settle(
        &tx,
        &record,
        "owner",
        &snap,
        &staged,
        &GitDisposition::Committed {
            receipt: receipt.clone(),
        },
    )
    .unwrap();
    let mut next = staged;
    next.executions[0].status = ExecutionStatus::Completed;
    let mut transport = next.executions[0].clone();
    transport.execution_id = ExecutionId::new("transport").unwrap();
    transport.step_id = StepId::new("push").unwrap();
    transport.node_id = NodeId::new("push-node").unwrap();
    transport.status = ExecutionStatus::Running;
    transport.accepted_output = None;
    transport.metadata = serde_json::json!({});
    next.current_step_id = Some(transport.step_id.clone());
    next.messages.push(WorkflowMessage {
        communication_id: CommunicationId::new("delivery").unwrap(),
        from_step_id: next.executions[0].step_id.clone(),
        to_step_id: transport.step_id.clone(),
        source_step_execution_id: commit.execution_id.clone(),
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Direct,
        payload: serde_json::json!({"ok":true}),
        created_order: 1,
        created_at: Utc::now(),
        transition_condition: None,
    });
    next.executions.push(transport);
    session::save_with_cancellation_settlement(&tx, &next, false).unwrap();
    let mut push = commit.clone();
    push.execution_id = ExecutionId::new("transport").unwrap();
    push.step_id = "push".into();
    push.node_id = "push-node".into();
    push.route = GitRoute::Push;
    let mut push_record = stage(&tx, &push, "owner").unwrap();
    let request = GitCommitPredecessorRequest {
        transport: push,
        claim_generation: None,
        commit_step_id: "step".into(),
        commit_node_id: "node".into(),
        commit_execution_id: commit.execution_id,
        communication_id: CommunicationId::new("delivery").unwrap(),
    };
    let read = |request: &GitCommitPredecessorRequest, owner| {
        crate::git_predecessor_read::read(&tx, request, owner).unwrap()
    };
    let found = read(&request, "owner").unwrap();
    assert_eq!(found.receipt, receipt);
    push_record.commit_predecessor = Some(found.clone());
    assert_eq!(found.settlement_execution_id, request.commit_execution_id);
    assert!(read(&request, "foreign").is_none());
    for change in 0..8 {
        let mut wrong = request.clone();
        match change {
            0 => wrong.transport.execution_id = ExecutionId::new("stale").unwrap(),
            1 => wrong.transport.route = GitRoute::Publish,
            2 => wrong.transport.route = GitRoute::Commit,
            3 => wrong.transport.capability_digest = "b".repeat(64),
            4 => wrong.commit_execution_id = ExecutionId::new("foreign").unwrap(),
            5 => wrong.commit_step_id = "wrong".into(),
            6 => wrong.commit_node_id = "wrong".into(),
            _ => wrong.communication_id = CommunicationId::new("wrong").unwrap(),
        }
        assert!(read(&wrong, "owner").is_none(), "case {change}");
    }
    // Claim-enabled sessions require the current generation and execution.
    tx.connection()
        .execute(
            "INSERT INTO workflow_claim_protocol(session_id,version) VALUES (?1,1)",
            params![request.transport.session_id.as_str()],
        )
        .unwrap();
    tx.connection().execute("INSERT INTO workflow_session_claims(session_id,generation,owner,phase,execution_id) VALUES (?1,'generation','owner','active',?2)", params![request.transport.session_id.as_str(),request.transport.execution_id.as_str()]).unwrap();
    assert!(read(&request, "owner").is_none());
    let mut claimed = request.clone();
    claimed.claim_generation = Some("stale".into());
    assert!(read(&claimed, "owner").is_none());
    claimed.claim_generation = Some("generation".into());
    assert!(read(&claimed, "owner").is_some());
    tx.connection()
        .execute(
            "DELETE FROM workflow_session_claims WHERE session_id=?1",
            params![request.transport.session_id.as_str()],
        )
        .unwrap();
    tx.connection()
        .execute(
            "DELETE FROM workflow_claim_protocol WHERE session_id=?1",
            params![request.transport.session_id.as_str()],
        )
        .unwrap();
    // A settled transport retry must not replace the Commit settlement identity.
    let mut failed = next.clone();
    failed.executions.last_mut().unwrap().status = ExecutionStatus::Failed;
    settle(
        &tx,
        &push_record,
        "owner",
        &next,
        &failed,
        &GitDisposition::NoEffect,
    )
    .unwrap();
    let mut replacement = failed.executions.last().unwrap().clone();
    replacement.execution_id = ExecutionId::new("retry").unwrap();
    replacement.status = ExecutionStatus::Running;
    failed.executions.push(replacement);
    session::save_with_cancellation_settlement(&tx, &failed, false).unwrap();
    let mut request = request;
    request.transport.execution_id = ExecutionId::new("retry").unwrap();
    stage(&tx, &request.transport, "owner").unwrap();
    assert_eq!(
        read(&request, "owner").unwrap().settlement_execution_id,
        request.commit_execution_id
    );
    tx.connection()
        .execute(
            "UPDATE workflow_git_attempts SET state='ambiguous' WHERE execution_id=?1",
            params![request.commit_execution_id.as_str()],
        )
        .unwrap();
    assert!(read(&request, "owner").is_none());
    tx.connection()
        .execute(
            "UPDATE workflow_git_attempts SET state='committed' WHERE execution_id=?1",
            params![request.commit_execution_id.as_str()],
        )
        .unwrap();
    tx.connection()
        .execute(
            "DELETE FROM workflow_attempt_proofs WHERE attempt_id=?1",
            params![request.commit_execution_id.as_str()],
        )
        .unwrap();
    assert!(read(&request, "owner").is_none());
    tx.connection()
        .execute(
            "INSERT INTO workflow_attempt_proofs(session_id,attempt_id,owner,settled) VALUES (?1,?2,'owner',1)",
            params![request.transport.session_id.as_str(), request.commit_execution_id.as_str()],
        )
        .unwrap();
    tx.connection()
        .execute(
            "UPDATE workflow_git_attempts SET receipt_digest='wrong' WHERE execution_id=?1",
            params![request.commit_execution_id.as_str()],
        )
        .unwrap();
    assert!(read(&request, "owner").is_none());
}
