//! Release a stopped takeover using the durable snapshot state.
use noko_clock::{Clock, SystemClock};
use noko_sqlitex::turso::params;
use noko_work::{
    ids::AttemptId,
    workstore::takeover::{self, ReleaseInput},
};

pub(super) fn failed_takeover(
    store: &noko_store_sqlite::SqliteStore,
    session: &str,
    attempt: &str,
    fence: u64,
    credential: &[u8],
) -> Result<(), String> {
    let attempt = AttemptId::new(attempt).map_err(|e| e.to_string())?;
    let now = SystemClock.now();
    let snapshot_exists =
        store
            .immediate_transaction(|tx| {
                let exists: bool = tx.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM workflow_runtime_snapshots WHERE session_id=?1)",
            params![session], |row| row.get::<_, i64>(0).map(|v| v != 0),
        ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                if !exists {
                    // A completed release is a no-op even after its credential was erased.
                    // Match all durable identifiers and never accept an active lease.
                    let released: bool = tx.connection().query_row(
                        "SELECT EXISTS(SELECT 1 FROM work_attempts a JOIN work_leases l ON l.session_id=a.session_id WHERE a.attempt_id=?1 AND a.session_id=?2 AND a.state='reconciled' AND a.launch_phase='terminal' AND l.fence=?3 AND l.state='released' AND EXISTS(SELECT 1 FROM work_evidence e WHERE e.id='evidence-takeover-release-' || a.attempt_id AND e.session_id=a.session_id))",
                        params![attempt.as_str(), session, i64::try_from(fence).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?],
                        |row| row.get::<_, i64>(0).map(|v| v != 0),
                    ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                    if !released {
                    takeover::release_snapshotless(
                        tx,
                        ReleaseInput {
                            attempt_id: &attempt,
                            fence,
                            lease_credential: credential,
                            now,
                        },
                    )
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                    }
                }
                Ok(exists)
            })
            .map_err(|e| e.to_string())?;
    if snapshot_exists {
        super::claimed::release_failed_attempt(
            store,
            session,
            attempt.as_str(),
            fence,
            credential,
        )?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::failed_takeover;
    use chrono::Utc;
    use noko_sqlitex::turso::params;
    use noko_store_sqlite::Tx;
    use noko_work::{
        attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata},
        enums::{AttemptState, LaunchPhase, TaskState},
        ids::{AttemptId, HandoverId, IntentId, TaskId},
        task::Task,
        workstore::{lease, schema},
    };
    use std::os::unix::fs::PermissionsExt;

    fn fixture() -> (tempfile::TempDir, noko_store_sqlite::SqliteStore) {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = root.path().canonicalize().unwrap();
        let mut db = noko_store_sqlite::schema::open(&path).unwrap();
        let now = Utc::now();
        let mut task = Task::new(
            TaskId::new("task").unwrap(),
            IntentId::new("intent").unwrap(),
            "title".into(),
            "instruction".into(),
        );
        task.state = TaskState::Running;
        task.fence = 3;
        let mut attempt = Attempt {
            id: AttemptId::new("source").unwrap(),
            task_id: task.id.clone(),
            generation: 1,
            session_id: "source-session".into(),
            entry: AttemptEntry::Start,
            lineage: None,
            isolation: None,
            state: AttemptState::Reconciled,
            outcome: None,
            launch: None,
            judged_attempt_id: None,
            takeover_lineage: None,
            superseded_by_fence: Some(2),
        };
        let transaction = db.connection_mut().transaction().unwrap();
        schema::initialize(
            &Tx::new(&transaction),
            &path.join("runtime-message-log.sqlite"),
        )
        .unwrap();
        transaction
            .execute(
                "INSERT INTO work_intents(id,payload_json) VALUES ('intent','{}')",
                [],
            )
            .unwrap();
        transaction.execute("INSERT INTO work_tasks(id,intent_id,version,fence,state,payload_json) VALUES ('task','intent',1,3,'running',?1)", params![serde_json::to_string(&task).unwrap()]).unwrap();
        transaction.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,generation,state,superseded_by_fence,payload_json) VALUES ('source-session','source','task',1,'reconciled',2,?1)", params![serde_json::to_string(&attempt).unwrap()]).unwrap();
        attempt.id = AttemptId::new("attempt").unwrap();
        attempt.session_id = "session".into();
        attempt.generation = 2;
        attempt.entry = AttemptEntry::Takeover {
            from_attempt_id: AttemptId::new("source").unwrap(),
            handover_id: HandoverId::new("handover").unwrap(),
        };
        attempt.state = AttemptState::Running;
        attempt.superseded_by_fence = None;
        attempt.launch = Some(AttemptLaunchMetadata {
            phase: LaunchPhase::NodeStarted,
            token_digest: String::new(),
            reserved_at: now,
            authorized_at: Some(now),
            node_started_at: Some(now),
            updated_at: now,
        });
        transaction.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,generation,state,launch_phase,payload_json) VALUES ('session','attempt','task',2,'running','nodeStarted',?1)", params![serde_json::to_string(&attempt).unwrap()]).unwrap();
        transaction.execute("INSERT INTO work_leases(session_id,fence,state,expires_at,credential_digest) VALUES ('session',3,'active',?1,?2)", params![(now + chrono::TimeDelta::minutes(5)).to_rfc3339(), lease::credential_digest(b"credential")]).unwrap();
        transaction.execute("INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES ('evidence-placement-attempt','task','session',?1)", params![r#"{"priorTaskState":"waiting"}"#]).unwrap();
        transaction.execute("INSERT INTO work_handovers(id,task_id,session_id,payload_json,digest,status) VALUES ('handover','task','source-session','{}','digest','transferred')", []).unwrap();
        transaction.commit().unwrap();
        (root, noko_store_sqlite::SqliteStore::from_database(db))
    }

    fn state(root: &std::path::Path) -> (String, i64, String, i64, String, String) {
        let db = noko_work::workstore::open_read_only(&root.canonicalize().unwrap())
            .unwrap()
            .unwrap();
        db.connection().query_row("SELECT t.state,t.fence,l.state,l.fence,a.state,a.launch_phase FROM work_tasks t JOIN work_attempts a ON a.task_id=t.id JOIN work_leases l ON l.session_id=a.session_id WHERE a.attempt_id='attempt'", [], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?))).unwrap()
    }

    #[test]
    fn snapshotless_release_is_idempotent() {
        let (root, store) = fixture();
        failed_takeover(&store, "session", "attempt", 3, b"credential").unwrap();
        let released = state(root.path());
        assert_eq!(released.0, "waiting");
        assert_eq!(released.2, "released");
        failed_takeover(&store, "session", "attempt", 3, b"credential").unwrap();
        assert_eq!(state(root.path()), released);
    }

    #[test]
    fn snapshotless_release_rejects_other_workers() {
        let (root, store) = fixture();
        let before = state(root.path());
        assert_eq!(
            (&*before.0, &*before.2, before.3, &*before.4),
            ("running", "active", 3, "running")
        );
        assert!(failed_takeover(&store, "session", "attempt", 3, b"wrong").is_err());
        assert!(failed_takeover(&store, "session", "attempt", 2, b"credential").is_err());
        assert_eq!(state(root.path()), before);
    }

    #[test]
    fn snapshot_failure_is_fenced_and_marks_session_failed() {
        use noko_session::model::{SessionId, SessionSnapshot, SessionStatus};
        let (root, store) = fixture();
        let id = SessionId::new("session").unwrap();
        let now = Utc::now();
        let snapshot = SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id.clone(),
            parent_session_id: None,
            workflow_id: noko_workflow::model::WorkflowId::new("workflow").unwrap(),
            status: SessionStatus::Running,
            failure_kind: None,
            current_step_id: None,
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: serde_json::json!({}),
            recovery_lineage: None,
            metadata: serde_json::json!({}),
        };
        store
            .immediate_transaction(|tx| noko_store_sqlite::session::save(tx, &snapshot))
            .unwrap();
        assert!(failed_takeover(&store, "session", "attempt", 3, b"wrong").is_err());
        failed_takeover(&store, "session", "attempt", 3, b"credential").unwrap();
        assert_eq!(
            noko_session::SessionStore::load(&store, &id)
                .unwrap()
                .status,
            SessionStatus::Failed
        );
        let after = state(root.path());
        assert_eq!((&*after.2, &*after.4), ("fenced", "terminal"));
    }
}
