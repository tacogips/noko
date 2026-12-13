//! Durable verification of terminal successor reports after registry loss.

use noko_session::SessionSnapshot;
use noko_sqlitex::turso::params;
use noko_store_sqlite::Tx;
use noko_work::{ids::AttemptId, workstore::report::read_takeover_continuation};
use serde_json::Value;

use super::{HandoverErrorCode, HandoverRuntimeBinding};

pub(super) fn verify(
    tx: &Tx<'_>,
    binding: &HandoverRuntimeBinding,
    attempt: &AttemptId,
    credential: &[u8],
    now: noko_clock::InstantUtc,
    submitted: &SessionSnapshot,
) -> Result<bool, HandoverErrorCode> {
    if !submitted.status.is_terminal() || submitted.session_id.as_str() != binding.session_id {
        return Ok(false);
    }
    let Ok(Some(packet)) = read_takeover_continuation(tx, attempt, binding.fence, credential, now)
    else {
        return Ok(false);
    };
    let Some(source) = packet
        .properties
        .get("fromSessionId")
        .and_then(Value::as_str)
    else {
        return Ok(false);
    };
    verify_persisted(tx, binding, source, submitted)
}

fn verify_persisted(
    tx: &Tx<'_>,
    binding: &HandoverRuntimeBinding,
    source: &str,
    submitted: &SessionSnapshot,
) -> Result<bool, HandoverErrorCode> {
    let fence = i64::try_from(binding.fence).map_err(|_| HandoverErrorCode::Unauthorized)?;
    let valid: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM workflow_execution_owners o JOIN workflow_execution_admissions d ON d.session_id=o.session_id JOIN workflow_session_claims c ON c.session_id=o.session_id AND c.owner=o.owner JOIN workflow_execution_owners so ON so.session_id=?1 JOIN workflow_execution_admissions sd ON sd.session_id=so.session_id WHERE o.session_id=?2 AND o.owner=so.owner AND o.workflow_name=so.workflow_name AND o.workflow_name=?3 AND c.phase='released' AND c.generation=json_extract(d.admission_json,'$.claimGeneration') AND json_extract(d.admission_json,'$.kind')='workTakeover' AND json_extract(d.admission_json,'$.taskId')=?4 AND json_extract(d.admission_json,'$.attemptId')=?5 AND json_extract(d.admission_json,'$.sessionId')=?2 AND json_extract(d.admission_json,'$.hostId')=?6 AND json_extract(d.admission_json,'$.fence')=?7 AND json_extract(d.admission_json,'$.workflowEvidence') IS NOT NULL AND json_extract(d.admission_json,'$.workflowEvidence')=json_extract(sd.admission_json,'$.workflowEvidence'))",
        params![source, &binding.session_id, submitted.workflow_id.as_str(), &binding.task_id, &binding.attempt_id, &binding.host_id, fence],
        |row| row.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(|_| HandoverErrorCode::Internal)?;
    if !valid {
        return Ok(false);
    }
    match noko_store_sqlite::session::load(tx, &submitted.session_id) {
        Ok(persisted) => Ok(persisted == *submitted),
        Err(_) => Ok(false),
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use noko_clock::Clock;
    use noko_session::{SessionId, SessionStatus};
    use noko_store_sqlite::{SqliteStore, schema, session};
    use noko_workflow::model::WorkflowId;
    use serde_json::json;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn persisted_terminal_report_accepts_exact_snapshot_and_rejects_forgery() {
        let root =
            std::env::temp_dir().join(format!("noko-terminal-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&root.canonicalize().unwrap()).unwrap());
        let now = noko_clock::SystemClock.now();
        let snapshot = |id: &str| SessionSnapshot {
            session_id: SessionId::new(id).unwrap(),
            root_session_id: SessionId::new(id).unwrap(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("workflow").unwrap(),
            status: SessionStatus::Completed,
            failure_kind: None,
            current_step_id: None,
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({"value": 1}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        let binding = HandoverRuntimeBinding {
            task_id: "task".into(),
            attempt_id: "attempt".into(),
            session_id: "successor".into(),
            fence: 2,
            host_id: "host".into(),
        };
        let terminal = snapshot("successor");
        store.immediate_transaction(|tx| {
            session::create_new(tx, &snapshot("source"))?;
            session::create_new(tx, &terminal)?;
            tx.connection().execute_batch(
                r#"INSERT INTO workflow_execution_owners VALUES ('source','owner','workflow'),('successor','owner','workflow');
                 INSERT INTO workflow_execution_admissions VALUES ('source',1,CAST('{"workflowEvidence":{"digest":"original"}}' AS BLOB)),('successor',1,CAST('{"kind":"workTakeover","taskId":"task","attemptId":"attempt","sessionId":"successor","hostId":"host","fence":2,"claimGeneration":"generation","workflowEvidence":{"digest":"original"}}' AS BLOB));
                 INSERT INTO workflow_session_claims(session_id,generation,owner,phase) VALUES ('successor','generation','owner','released');"#
            ).unwrap();
            assert!(verify_persisted(tx, &binding, "source", &terminal).unwrap());
            let mut forged = terminal.clone();
            forged.variables = json!({"value": 2});
            assert!(!verify_persisted(tx, &binding, "source", &forged).unwrap());
            tx.connection().execute("UPDATE workflow_execution_owners SET owner='other' WHERE session_id='successor'", []).unwrap();
            assert!(!verify_persisted(tx, &binding, "source", &terminal).unwrap());
            Ok(())
        }).unwrap();
        drop(store);
        std::fs::remove_dir_all(root).unwrap();
    }
}
