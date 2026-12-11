#![cfg(unix)]
use noko_runner::runner::rerun::history::{commit_preserved, prepare_preserved};
use noko_session::{
    AcceptedReviewReceipt, ExecutionId, ExecutionStatus, RerunCommit, RerunStore, SessionId,
    SessionSnapshot, SessionStatus, SessionStore, StepExecution, StoreError,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition, WorkflowId},
    validate::{DefaultValidator, NodePayloads, PluginCatalog, ValidationContext},
};
use serde_json::json;
use std::{os::unix::fs::PermissionsExt, sync::Mutex};

struct RecordingStore<'a> {
    inner: &'a SqliteStore,
    commit: Mutex<Option<RerunCommit>>,
}
impl SessionStore for RecordingStore<'_> {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.inner.load(id)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        self.inner.save(snapshot)
    }
    fn review_receipt(
        &self,
        session: &SessionId,
        execution: &ExecutionId,
    ) -> Result<Option<AcceptedReviewReceipt>, StoreError> {
        self.inner.review_receipt(session, execution)
    }
}
impl RerunStore for RecordingStore<'_> {
    fn commit_rerun(&self, commit: &RerunCommit) -> Result<(), StoreError> {
        *self.commit.lock().unwrap() = Some(commit.clone());
        self.inner.commit_rerun(commit)
    }
}

fn exercise(commit: bool, entry_override: bool) {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let store =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(if entry_override { json!({"id":"demo", "nodes":[{"id":"s0","kind":"agent"},{"id":"s1","kind":"agent"}], "transitions":[{"fromStepId":"s0","target":{"kind":"local","toStepId":"s1"}}]}) } else { json!({"id":"demo", "nodes":[{"id":"s1","kind":"agent"}]}) }).unwrap(),
    )
    .unwrap();
    let workflow = DefaultValidator
        .validate_with_payloads(definition, &payloads, &context)
        .unwrap();
    let now = chrono::Utc::now();
    let source_id = SessionId::new("source").unwrap();
    let target = StepId::new("s1").unwrap();
    let source = SessionSnapshot {
        session_id: source_id.clone(),
        root_session_id: source_id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("demo").unwrap(),
        status: SessionStatus::Failed,
        failure_kind: None,
        current_step_id: Some(target.clone()),
        created_at: now,
        updated_at: now,
        executions: vec![StepExecution {
            execution_id: ExecutionId::new("execution").unwrap(),
            step_id: target.clone(),
            node_id: NodeId::new("s1").unwrap(),
            attempt: 1,
            status: ExecutionStatus::Failed,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: json!({"_rielaInput":{"communicationIds":[]}}),
            accepted_output: None,
            output_digest: None,
            started_at: now,
            completed_at: Some(now),
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: json!({}),
        }],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: if entry_override {
            json!({"_nokoEntryStep":"s1"})
        } else {
            json!({})
        },
    };
    store
        .create_owned_snapshot(&source, "owner", "demo")
        .unwrap();
    let mut destination = source.clone();
    destination.session_id = SessionId::new("destination").unwrap();
    destination.parent_session_id = Some(source_id.clone());
    destination.status = SessionStatus::Created;
    destination.executions.clear();
    destination.recovery_lineage = Some(serde_json::from_value(json!({"entryMode":"rerun", "sourceSessionId":source_id.as_str(), "parentSessionId":source_id.as_str(), "rootSessionId":source_id.as_str(), "inputReusePolicy":"source-session"})).unwrap());
    let payload_value = serde_json::to_value(&payloads).unwrap();
    let prepared = prepare_preserved(
        &store,
        &source,
        destination.clone(),
        &workflow,
        &payload_value,
        &target,
        ("owner", "demo"),
    )
    .unwrap();
    assert_eq!(store.load(&source_id).unwrap(), source);
    assert!(matches!(
        store.load(&destination.session_id),
        Err(StoreError::NotFound)
    ));
    if commit {
        let recording = RecordingStore {
            inner: &store,
            commit: Mutex::new(None),
        };
        let result = commit_preserved(
            &recording,
            &source,
            destination,
            &workflow,
            &payload_value,
            &target,
            ("owner", "demo"),
        )
        .unwrap();
        assert_eq!(recording.commit.lock().unwrap().as_ref(), Some(&prepared));
        assert_eq!(result, prepared.destination);
        assert_eq!(
            store.load(&result.session_id).unwrap(),
            prepared.destination
        );
    } else {
        store.commit_rerun(&prepared).unwrap();
        assert_eq!(
            store.load(&prepared.destination.session_id).unwrap(),
            prepared.destination
        );
    }
}
#[test]
fn prepare_preserved_matches_commit_preserved() {
    exercise(true, false);
}
#[test]
fn prepare_preserved_does_not_write() {
    exercise(false, false);
}

#[test]
fn preserved_rerun_accepts_metadata_entry_step() {
    exercise(false, true);
}
