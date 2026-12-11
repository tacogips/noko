use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_session::{
    AcceptedReviewReceipt, ExecutionId, ExecutionStatus, SessionId, SessionSnapshot, SessionStatus,
    SessionStore, StepExecution,
};
use noko_store_sqlite::{SqliteStore, schema, session::ReviewPublication};
use noko_workflow::model::{NodeId, StepId, WorkflowId};
use serde::Deserialize;
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Runtime.RerunReview",
        function: "receipt",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "mayReplay",
        }),
    },
    AdapterEntry {
        module: "Runtime.RerunReview",
        function: "mayReplay",
        kind: AdapterKind::Relational {
            call: replay,
            relation: same_boolean,
            why: "The store persists receipt fields separately from owner, session, and execution bindings; replay compares the joined identity.",
        },
    },
    AdapterEntry {
        module: "Runtime.RerunReview",
        function: "mayCommit",
        kind: AdapterKind::Relational {
            call: commit,
            relation: same_boolean,
            why: "The model read witnesses correspond to source snapshots and persisted review receipts rechecked inside the SQLite transaction.",
        },
    },
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Identity {
    owner: String,
    session: String,
    execution: String,
    gate: String,
    workflow_digest: String,
    output_digest: String,
}
#[derive(Deserialize)]
struct ReplayArgs {
    stored: Option<Identity>,
    expected: Identity,
}
fn failure(e: impl std::fmt::Display) -> AdapterError {
    AdapterError::Rust(e.to_string())
}
fn same_boolean(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
fn replay(v: &Value) -> Result<Value, AdapterError> {
    let args: ReplayArgs =
        serde_json::from_value(v.clone()).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let dir = tempfile::TempDir::new().map_err(failure)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(failure)?;
    }
    let store = SqliteStore::from_database(
        schema::open(&dir.path().canonicalize().map_err(failure)?).map_err(failure)?,
    );
    let Some(identity) = args.stored.as_ref() else {
        return Ok(json!(false));
    };
    let id = SessionId::new(&identity.session).map_err(|e| AdapterError::Domain(e.to_string()))?;
    let execution =
        ExecutionId::new(&identity.execution).map_err(|e| AdapterError::Domain(e.to_string()))?;
    let time = chrono::DateTime::from_timestamp(1, 0)
        .ok_or_else(|| AdapterError::Domain("time".into()))?;
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").map_err(failure)?,
        status: SessionStatus::Failed,
        failure_kind: None,
        current_step_id: None,
        created_at: time,
        updated_at: time,
        executions: vec![StepExecution {
            execution_id: execution.clone(),
            step_id: StepId::new("step").map_err(failure)?,
            node_id: NodeId::new("node").map_err(failure)?,
            attempt: 1,
            status: ExecutionStatus::Completed,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: json!({}),
            accepted_output: Some(json!({})),
            output_digest: None,
            started_at: time,
            completed_at: Some(time),
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: json!({}),
        }],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    store
        .create_owned_snapshot(&snapshot, &identity.owner, "workflow")
        .map_err(failure)?;
    if args.stored.is_some() {
        let receipt = AcceptedReviewReceipt {
            gate_id: identity.gate.clone(),
            workflow_digest: identity.workflow_digest.clone(),
            output_digest: identity.output_digest.clone(),
        };
        store
            .save_review_publication(
                &snapshot,
                &ReviewPublication::Receipt {
                    snapshot: &snapshot,
                    execution: &execution,
                    receipt: &receipt,
                },
            )
            .map_err(failure)?;
    }
    let expected = &args.expected;
    let (Ok(expected_session), Ok(expected_execution)) = (
        SessionId::new(&expected.session),
        ExecutionId::new(&expected.execution),
    ) else {
        return Ok(json!(false));
    };
    let owned = store
        .load_owned_snapshot(&expected_session, &expected.owner)
        .map_err(failure)?
        .is_some();
    let found = store
        .review_receipt(&expected_session, &expected_execution)
        .map_err(failure)?;
    Ok(json!(
        owned
            && found.is_some_and(|r| r.gate_id == expected.gate
                && r.workflow_digest == expected.workflow_digest
                && r.output_digest == expected.output_digest)
    ))
}

#[derive(serde::Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Witness {
    session: String,
    owner: String,
    snapshot_digest: String,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CommitArgs {
    expected_prefix: Vec<Witness>,
    live_prefix: Vec<Witness>,
    expected_reviews: Vec<Witness>,
    live_reviews: Vec<Witness>,
}
fn commit(v: &Value) -> Result<Value, AdapterError> {
    use noko_session::{ReviewReceiptBinding, store::RerunCommit};
    let a: CommitArgs =
        serde_json::from_value(v.clone()).map_err(|e| AdapterError::Decode(e.to_string()))?;
    if a.expected_prefix.len() != 1
        || a.live_prefix.len() != 1
        || a.expected_reviews.len() > 1
        || a.live_reviews.len() > 1
    {
        return Err(AdapterError::Domain(
            "one source witness and at most one review witness".into(),
        ));
    }
    let ep = serde_json::to_string(&a.expected_prefix[0]).map_err(failure)?;
    let lp = serde_json::to_string(&a.live_prefix[0]).map_err(failure)?;
    let er = a
        .expected_reviews
        .first()
        .map(serde_json::to_string)
        .transpose()
        .map_err(failure)?;
    let lr = a
        .live_reviews
        .first()
        .map(serde_json::to_string)
        .transpose()
        .map_err(failure)?;
    let dir = tempfile::TempDir::new().map_err(failure)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(failure)?;
    }
    let store = SqliteStore::from_database(
        schema::open(&dir.path().canonicalize().map_err(failure)?).map_err(failure)?,
    );
    let id = SessionId::new("source").map_err(failure)?;
    let execution = ExecutionId::new("execution").map_err(failure)?;
    let time = chrono::DateTime::from_timestamp(1, 0)
        .ok_or_else(|| AdapterError::Domain("time".into()))?;
    let mut source = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").map_err(failure)?,
        status: SessionStatus::Failed,
        failure_kind: None,
        current_step_id: None,
        created_at: time,
        updated_at: time,
        executions: vec![StepExecution {
            execution_id: execution.clone(),
            step_id: StepId::new("step").map_err(failure)?,
            node_id: NodeId::new("node").map_err(failure)?,
            attempt: 1,
            status: ExecutionStatus::Completed,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: json!({}),
            accepted_output: Some(json!({})),
            output_digest: None,
            started_at: time,
            completed_at: Some(time),
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: json!({}),
        }],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({"digest": lp}),
    };
    let ancestor_id = SessionId::new("ancestor").map_err(failure)?;
    let mut ancestor = source.clone();
    ancestor.session_id = ancestor_id.clone();
    ancestor.root_session_id = ancestor_id.clone();
    ancestor.metadata = json!({});
    source.executions[0].set_imported_from(
        json!({"sessionId":"ancestor", "executionId":"execution", "communicationIds":{}}),
    );
    store
        .create_owned_snapshot(&ancestor, "owner", "workflow")
        .map_err(failure)?;
    store
        .create_owned_snapshot(&source, "owner", "workflow")
        .map_err(failure)?;
    let receipt = |digest: &str| AcceptedReviewReceipt {
        gate_id: "gate".into(),
        workflow_digest: "workflow".into(),
        output_digest: digest.into(),
    };
    if let Some(digest) = &lr {
        store
            .save_review_publication(
                &ancestor,
                &ReviewPublication::Receipt {
                    snapshot: &ancestor,
                    execution: &execution,
                    receipt: &receipt(digest),
                },
            )
            .map_err(failure)?;
    }
    let mut expected_source = source.clone();
    expected_source.metadata = json!({"digest":ep});
    let mut destination = source.clone();
    destination.session_id = SessionId::new("destination").map_err(failure)?;
    destination.status = SessionStatus::Created;
    destination.parent_session_id = Some(id.clone());
    destination.recovery_lineage = Some(serde_json::from_value(json!({"entryMode":"rerun", "sourceSessionId":"source", "parentSessionId":"source", "rootSessionId":"source", "inputReusePolicy":"source-session"})).map_err(failure)?);
    destination.executions[0].set_imported_from(
        json!({"sessionId":"source", "executionId":"execution", "communicationIds":{}}),
    );
    let commit = RerunCommit {
        expected_source,
        preserve_history: true,
        expected_ancestors: vec![ancestor],
        selected_execution_ids: vec![execution.clone()],
        review_execution_ids: vec![],
        expected_review_receipts: vec![ReviewReceiptBinding {
            session_id: ancestor_id,
            execution_id: execution,
            receipt: er.as_deref().map(receipt),
        }],
        destination,
        owner: "owner".into(),
        workflow_name: "workflow".into(),
    };
    match store.commit_rerun_with_admission(&commit, None) {
        Ok(()) => Ok(json!(true)),
        Err(
            noko_session::store::StoreError::InvocationConflict
            | noko_session::store::StoreError::InvalidHistory(_),
        ) => Ok(json!(false)),
        Err(error) => Err(failure(error)),
    }
}
