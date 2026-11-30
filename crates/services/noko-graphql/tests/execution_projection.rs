#![cfg(unix)]
use noko_graphql::{
    Scope,
    execution::{ExecutionPrincipal, SqliteExecutionReader},
};
use noko_session::{
    model::{
        ExecutionId, ExecutionStatus, SessionId, SessionSnapshot, SessionStatus, StepExecution,
    },
    store::{RuntimeTx, SessionStore},
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::model::{
    Transition, TransitionTarget, WorkflowId,
    ids::{NodeId, StepId, TransitionLabel},
};
use serde_json::json;
use std::{os::unix::fs::PermissionsExt, sync::Arc};

fn snapshot(id: &str) -> SessionSnapshot {
    let id = SessionId::new(id).unwrap();
    let now = "2026-12-01T04:00:00Z"
        .parse::<noko_clock::InstantUtc>()
        .unwrap();
    let transitions: Vec<_> = ["accepted", "rejected"]
        .into_iter()
        .map(|label| Transition {
            from_step_id: StepId::new("source").unwrap(),
            target: TransitionTarget::Local {
                to_step_id: StepId::new("shared-destination").unwrap(),
                condition: None,
                label: Some(TransitionLabel::new(label).unwrap()),
            },
        })
        .collect();
    let labels = [
        transitions[0].target.label(),
        transitions[1].target.label(),
        None,
    ];
    let executions = labels
        .into_iter()
        .enumerate()
        .map(|(i, label)| {
            let mut execution = StepExecution {
                execution_id: ExecutionId::new(format!("exec-{i}")).unwrap(),
                step_id: StepId::new("source").unwrap(),
                node_id: NodeId::new("source").unwrap(),
                attempt: 1,
                status: ExecutionStatus::Completed,
                failure_kind: None,
                failure_reason: None,
                input_snapshot: json!({}),
                accepted_output: None,
                output_digest: None,
                started_at: now,
                completed_at: Some(now),
                tokens: 0,
                cost: 0,
                duration_ms: 0,
                backend: None,
                metadata: json!({}),
            };
            execution.set_selected_transition_label(label);
            execution
        })
        .collect();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow-id").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions,
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}
fn principal(id: &str) -> ExecutionPrincipal {
    ExecutionPrincipal {
        id: id.into(),
        locally_trusted: false,
        scope: Scope::Read,
    }
}
#[test]
fn reopened_snapshot_is_owner_scoped_and_preserves_selected_labels() {
    let root = std::env::temp_dir().canonicalize().unwrap().join(format!(
        "noko-execution-projection-{}",
        uuid::Uuid::new_v4()
    ));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = SqliteStore::from_database(schema::open(&root).unwrap());
    let snap = snapshot("session-1");
    store
        .create_owned_snapshot(&snap, "owner-a", "workflow-name")
        .unwrap();
    assert!(
        store
            .create_owned_snapshot(&snap, "owner-b", "workflow-name")
            .is_err()
    );
    let mut updated = snap.clone();
    updated.metadata = json!({"updated": true});
    store.save(&updated).unwrap();
    let legacy = snapshot("legacy-unowned");
    store.save(&legacy).unwrap();
    assert!(
        store
            .create_owned_snapshot(&legacy, "owner-a", "workflow-name")
            .is_err()
    );
    drop(store);
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let reader = SqliteExecutionReader::new(store.clone());
    let projection = reader
        .workflow_execution(&principal("owner-a"), "session-1")
        .unwrap()
        .unwrap();
    assert_eq!(projection.session.session_id, "session-1");
    assert_eq!(projection.session.workflow_id, "workflow-id");
    assert_eq!(projection.session.workflow_name, "workflow-name");
    assert_eq!(
        projection
            .session
            .transitions
            .iter()
            .map(|t| t.when.as_deref())
            .collect::<Vec<_>>(),
        vec![Some("accepted"), Some("rejected"), None]
    );
    assert_eq!(
        projection
            .node_executions
            .iter()
            .map(|n| n.node_exec_id.as_str())
            .collect::<Vec<_>>(),
        vec!["exec-0", "exec-1", "exec-2"]
    );
    assert!(
        reader
            .workflow_execution(&principal("owner-b"), "session-1")
            .unwrap()
            .is_none()
    );
    assert!(
        reader
            .workflow_execution(&principal("owner-a"), "missing")
            .unwrap()
            .is_none()
    );
    assert!(
        reader
            .workflow_execution(&principal("owner-a"), "legacy-unowned")
            .unwrap()
            .is_none()
    );
    store
        .transaction(|tx| {
            tx.delete_family_tx(std::slice::from_ref(&snap.session_id))?;
            Ok(())
        })
        .unwrap();
    store.save(&snap).unwrap();
    assert!(
        reader
            .workflow_execution(&principal("owner-a"), "session-1")
            .unwrap()
            .is_none()
    );
    drop(reader);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}
