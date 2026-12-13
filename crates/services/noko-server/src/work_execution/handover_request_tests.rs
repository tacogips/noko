#![cfg(unix)]

use super::handover_request::WorkHandoverExecutor;
use super::*;
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginDispatchContext,
    PluginExecutionRequest, PluginExecutor,
};
use noko_sqlitex::turso::params;
use noko_workflow::{
    model::{PluginId, StepId, WorkflowId},
    plugin::AuthorizedPluginTarget,
};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;

struct Reject;
impl PluginExecutor for Reject {
    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("fallback".into())) })
    }
}

#[tokio::test]
async fn handover_executor_rejects_stale_scheduler_bindings() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        noko_store_sqlite::schema::open(&path).unwrap(),
    ));
    let now: noko_clock::InstantUtc = "2026-12-01T04:00:00Z".parse().unwrap();
    let credential = noko_work::workstore::lease::credential_digest(b"lease");
    let evidence = json!({"workflow":{},"payloads":{}});
    let admission = json!({"kind":"workStart","taskId":"task","attemptId":"attempt","hostId":"host","claimGeneration":"generation","workflowEvidence":evidence,"fence":1,"sessionId":"session","leaseCredentialDigest":credential});
    store.immediate_transaction(|tx| {
        noko_work::workstore::schema::initialize(tx, &path.join("runtime-message-log.sqlite")).unwrap();
        let db=tx.connection();
        db.execute_batch("INSERT INTO work_intents VALUES('intent','{}'); INSERT INTO work_tasks VALUES('task','intent',1,1,'running','{}'); INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,payload_json) VALUES('session','attempt','task','running',1,'nodeStarted','{}'); INSERT INTO workflow_execution_owners VALUES('session','owner','workflow'); INSERT INTO workflow_session_claims VALUES('session','generation','owner','active','execution'); INSERT INTO work_evidence VALUES('evidence-placement-attempt','task','session','{\"kind\":\"placement\",\"hostId\":\"host\"}');").unwrap();
        db.execute("INSERT INTO workflow_execution_admissions VALUES('session',1,?1)", params![serde_json::to_vec(&admission).unwrap()]).unwrap();
        db.execute("INSERT INTO work_leases VALUES('session',1,'active',?1,'2026-12-02T04:00:00Z')", params![&credential]).unwrap();
        Ok(())
    }).unwrap();
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/handover-request").unwrap(),
    };
    let request = PluginExecutionRequest {
        operation_id: "op".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let config = json!({"reason":"userInputRequired","question":{"id":"q","text":"Choose"},"resumeStepId":"next"});
    let workflow = WorkflowId::new("workflow").unwrap();
    for field in [
        "owner",
        "attempt",
        "fence",
        "lease",
        "host",
        "generation",
        "workflow",
    ] {
        let mut executor = WorkHandoverExecutor {
            fallback: Arc::new(Reject),
            store: store.clone(),
            clock: Arc::new(noko_clock::FakeClock::new(now)),
            binding: HandoverRuntimeBinding {
                task_id: "task".into(),
                attempt_id: "attempt".into(),
                session_id: "session".into(),
                fence: 1,
                host_id: "host".into(),
            },
            owner: "owner".into(),
            generation: "generation".into(),
            credential_digest: credential.clone(),
            workflow: workflow.clone(),
            evidence: evidence.to_string(),
        };
        match field {
            "owner" => executor.owner = "other".into(),
            "attempt" => executor.binding.attempt_id = "other".into(),
            "fence" => executor.binding.fence = 2,
            "lease" => executor.credential_digest = "other".into(),
            "host" => executor.binding.host_id = "other".into(),
            "generation" => executor.generation = "other".into(),
            "workflow" => executor.evidence = "{}".into(),
            _ => unreachable!(),
        }
        assert!(
            executor
                .execute_for_step(
                    &target,
                    &request,
                    PluginAuthoredContext {
                        version: Some("1"),
                        config: config.as_object()
                    },
                    PluginDispatchContext {
                        workflow_id: &workflow,
                        step_id: &StepId::new("s").unwrap(),
                        execution_identity: None,
                        fanout_join: None,
                    }
                )
                .await
                .is_err(),
            "{field}"
        );
    }
    let count: i64 = store
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row("SELECT count(*) FROM work_handover_requests", [], |r| {
                    r.get(0)
                })
                .unwrap())
        })
        .unwrap();
    assert_eq!(count, 0);
}
