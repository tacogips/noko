use chrono::Utc;
use noko_session::{
    CommunicationId, ExecutionId, MessageDeliveryKind, MessageLifecycleStatus, SessionId,
    SessionSnapshot, SessionStatus, WorkflowMessage, resolve_inbox,
};
use noko_workflow::model::{StepId, WorkflowId};
use serde_json::json;

#[test]
fn inbox_elides_top_level_variables_and_reuses_identical_payloads() {
    let id = SessionId::new("s").unwrap();
    let source = StepId::new("source").unwrap();
    let target = StepId::new("target").unwrap();
    let now = Utc::now();
    let make_message = |id: &str, order: u64| WorkflowMessage {
        communication_id: CommunicationId::new(id).unwrap(),
        from_step_id: source.clone(),
        to_step_id: target.clone(),
        source_step_execution_id: ExecutionId::new("e").unwrap(),
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Direct,
        payload: json!({"shared":{"x":1},"value":"v"}),
        created_order: order,
        created_at: now,
        transition_condition: None,
    };
    let mut snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("w").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: Some(target.clone()),
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![make_message("later", 2), make_message("first", 1)],
        variables: json!({"shared":{"x":1}}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let result = resolve_inbox(&snapshot, &target).unwrap();
    assert_eq!(
        result["_rielaInput"]["communicationIds"],
        json!(["first", "later"])
    );
    assert_eq!(
        result["_rielaInput"]["messages"][0]["payload"],
        json!({"$rielaElidedKeys":["shared"],"value":"v"})
    );
    assert_eq!(
        result["_rielaInput"]["messages"][1]["payload"],
        json!({"$rielaSameAs":"/_rielaInput/messages/0/payload"})
    );
    snapshot.variables = json!({"_rielaInput":{"original":true},"shared":1});
    snapshot.messages[0].payload = json!({"_rielaInput":{"original":true},"shared":1});
    snapshot.messages[1].payload = json!({"$rielaElidedKeys":["original"],"shared":1});
    let reserved = resolve_inbox(&snapshot, &target).unwrap();
    assert_eq!(
        reserved["_rielaInput"]["messages"][0]["payload"],
        json!({"$rielaElidedKeys":["original"],"shared":1})
    );
    assert_eq!(
        reserved["_rielaInput"]["messages"][1]["payload"],
        json!({"_rielaInput":{"original":true},"$rielaElidedKeys":["shared"]})
    );
    snapshot.messages[0].payload = json!({"findings":[{"id":"f-1","message":"review"}]});
    snapshot.messages[1].payload = json!({"findings":"invalid"});
    let projection = snapshot
        .project(&noko_session::ProjectionRequest { step_id: target })
        .unwrap();
    assert_eq!(projection.findings.len(), 1);
    assert_eq!(projection.findings[0].id, "f-1");
    assert_eq!(projection.diagnostics.len(), 1);
}
