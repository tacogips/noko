use super::*;
use chrono::Utc;
use noko_registry::definition::document::Runtime;
use noko_session::{CommunicationId, SessionId, SessionStatus, StepExecution, WorkflowMessage};
use noko_workflow::model::{NodeId, WorkflowId};
use serde_json::json;
use std::collections::BTreeMap;

fn fixture() -> (Document, SessionSnapshot) {
    let workflow = serde_json::from_value(json!({"id":"example","nodes":[{"id":"context","kind":"plugin","pluginId":"noko/improve-workflow-context"},{"id":"proposer","kind":"agent"},{"id":"apply","kind":"plugin","pluginId":"noko/improve-workflow-apply"}],"steps":[{"id":"context","nodeId":"context","transitions":[{"toStepId":"proposer"}]},{"id":"proposer","nodeId":"proposer","transitions":[{"toStepId":"apply"}]},{"id":"apply","nodeId":"apply"}]})).unwrap();
    let document = Document {
        format_version: 1,
        runtime: Runtime {
            workflow,
            node_payloads: Default::default(),
            package_manifest: None,
        },
        authored_files: BTreeMap::new(),
    };
    let time = Utc::now();
    let execution = |id: &str, status, output: Option<Value>| StepExecution {
        execution_id: ExecutionId::new(id).unwrap(),
        step_id: StepId::new(id).unwrap(),
        node_id: NodeId::new(id).unwrap(),
        attempt: 1,
        status,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: Value::Null,
        output_digest: output
            .as_ref()
            .map(noko_runner::runner::rerun::history::commitment),
        accepted_output: output,
        started_at: time,
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: Value::Null,
    };
    let message = |id: &str, payload: Value| WorkflowMessage {
        communication_id: CommunicationId::new(id).unwrap(),
        from_step_id: StepId::new(id).unwrap(),
        to_step_id: StepId::new(if id == "context" { "proposer" } else { "apply" }).unwrap(),
        source_step_execution_id: ExecutionId::new(id).unwrap(),
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Direct,
        payload,
        created_order: 0,
        created_at: time,
        transition_condition: None,
    };
    let context = json!({"status":"ok"});
    let proposal = json!({"patch":[]});
    let session = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: session.clone(),
        root_session_id: session,
        parent_session_id: None,
        workflow_id: WorkflowId::new("example").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: Some(StepId::new("apply").unwrap()),
        created_at: time,
        updated_at: time,
        executions: vec![
            execution("context", ExecutionStatus::Completed, Some(context.clone())),
            execution(
                "proposer",
                ExecutionStatus::Completed,
                Some(proposal.clone()),
            ),
            execution("apply", ExecutionStatus::Running, None),
        ],
        messages: vec![message("context", context), message("proposer", proposal)],
        variables: Value::Null,
        recovery_lineage: None,
        metadata: Value::Null,
    };
    (document, snapshot)
}
#[test]
fn provenance_requires_graph_messages_digest_and_execution_order() {
    let (document, mut snapshot) = fixture();
    let step = StepId::new("apply").unwrap();
    let execution = ExecutionId::new("apply").unwrap();
    let resolve_inputs =
        |snapshot: &SessionSnapshot| resolve(&document, snapshot, &step, &execution).is_ok();
    assert!(resolve_inputs(&snapshot));
    snapshot.executions[0].output_digest = None;
    assert!(!resolve_inputs(&snapshot));
    snapshot.executions[0].output_digest = Some(noko_runner::runner::rerun::history::commitment(
        &snapshot.messages[0].payload,
    ));
    snapshot.messages[0].payload = json!({"forged":true});
    assert!(!resolve_inputs(&snapshot));
    snapshot.messages[0].payload = snapshot.executions[0].accepted_output.clone().unwrap();
    snapshot.messages[1].from_step_id = StepId::new("context").unwrap();
    assert!(!resolve_inputs(&snapshot));
    snapshot.messages[1].from_step_id = StepId::new("proposer").unwrap();
    snapshot.executions.swap(0, 1);
    assert!(!resolve_inputs(&snapshot));
}

#[test]
fn resolve_pending_requires_terminal_failed_apply_attempt() {
    let (document, mut snapshot) = fixture();
    snapshot.status = SessionStatus::Failed;
    snapshot.executions[2].status = ExecutionStatus::Running;
    assert!(resolve_pending(&document, &snapshot).is_err());
    snapshot.executions[2].status = ExecutionStatus::Completed;
    assert!(resolve_pending(&document, &snapshot).is_err());
    snapshot.executions[2].status = ExecutionStatus::Failed;
    assert!(resolve_pending(&document, &snapshot).is_ok());
    snapshot.status = SessionStatus::Running;
    assert!(resolve_pending(&document, &snapshot).is_err());
    snapshot.status = SessionStatus::Failed;
    snapshot.executions.swap(1, 2);
    assert!(resolve_pending(&document, &snapshot).is_err());
    snapshot.executions.swap(1, 2);
    snapshot.messages.pop();
    assert!(resolve_pending(&document, &snapshot).is_err());
}
