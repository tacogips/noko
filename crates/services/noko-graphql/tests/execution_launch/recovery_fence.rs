use super::*;
use noko_graphql::execution::ResumeSessionInput;

#[tokio::test]
async fn reopened_pending_session_rejects_resume_before_lock_or_dispatch() {
    let root = std::env::temp_dir().join(format!("noko-fence-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let registry = Arc::new(
        noko_retention::exec_lock::SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
            root.join("runtime-message-log.sqlite"),
        ),
    );
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let factory = Arc::new(Factory {
        clock: clock.clone(),
        output: Arc::new(Output(Mutex::new(None))),
        wait_seconds: 0,
    });
    let provider = SqliteExecutionProvider::new(store.clone(), factory.clone(), clock.clone());
    let completed = provider
        .execute_workflow(&principal("owner"), input())
        .await
        .unwrap();
    let mut snapshot = store
        .load(&SessionId::new(completed.session_id).unwrap())
        .unwrap();
    let id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    snapshot.session_id = id.clone();
    snapshot.root_session_id = id.clone();
    snapshot.status = SessionStatus::Running;
    snapshot.current_step_id = Some(StepId::new("start").unwrap());
    snapshot.executions.clear();
    store
        .create_owned_snapshot(&snapshot, "owner", "trusted")
        .unwrap();
    drop(provider);
    drop(store);
    let reopened = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let provider = SqliteExecutionProvider::new(reopened.clone(), factory, clock)
        .with_execution_locks(registry.clone());
    let request = ResumeSessionInput {
        workflow_id: "fixture".into(),
        session_id: id.as_str().into(),
        manager_session_id: None,
    };
    assert!(
        provider
            .resume_session(&principal("owner"), request)
            .await
            .is_err()
    );
    assert_eq!(reopened.load(&id).unwrap(), snapshot);
    drop(provider);
    drop(reopened);
    drop(registry);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn resume_settles_inbound_crash_after_commit_before_dispatch() {
    let root = std::env::temp_dir().join(format!("noko-inbound-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.canonicalize().unwrap();
    let lock_dir = path.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let registry = Arc::new(
        noko_retention::exec_lock::SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
            path.join("runtime-message-log.sqlite"),
        ),
    );
    let store = Arc::new(SqliteStore::from_database(schema::open(&path).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let factory = Arc::new(Factory {
        clock: clock.clone(),
        output: Arc::new(Output(Mutex::new(None))),
        wait_seconds: 0,
    });
    let provider = SqliteExecutionProvider::new(store.clone(), factory.clone(), clock.clone());
    let completed = provider
        .execute_workflow(&principal("owner"), input())
        .await
        .unwrap();
    let mut snapshot = store
        .load(&SessionId::new(completed.session_id).unwrap())
        .unwrap();
    let id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    snapshot.session_id = id.clone();
    snapshot.root_session_id = id.clone();
    snapshot.status = SessionStatus::Created;
    snapshot.executions.clear();
    snapshot.messages.clear();
    store
        .immediate_transaction(|tx| {
            noko_store_sqlite::inbound_receipts::claim_inbound_receipt_in(
                tx,
                "origin",
                "fixture",
                "event",
                id.as_str(),
            )?;
            noko_store_sqlite::attempt_proof::create_claimed_in(
                tx,
                &snapshot,
                "owner",
                "trusted",
                &serde_json::json!({}),
                "crash-generation",
            )
        })
        .unwrap();
    store.transaction(|tx| {
        let protocol: i64 = tx.connection().query_row("SELECT count(*) FROM workflow_claim_protocol WHERE session_id=?1", [id.as_str()], |row| row.get(0)).unwrap();
        let reserved: i64 = tx.connection().query_row("SELECT count(*) FROM workflow_session_claims WHERE session_id=?1 AND generation='crash-generation' AND phase='reserved'", [id.as_str()], |row| row.get(0)).unwrap();
        assert_eq!((protocol, reserved), (1, 1));
        Ok(())
    }).unwrap();
    drop(provider);
    drop(store);
    let reopened = Arc::new(SqliteStore::from_database(schema::open(&path).unwrap()));
    let provider = SqliteExecutionProvider::new(reopened.clone(), factory, clock)
        .with_execution_locks(registry);
    let request = ResumeSessionInput {
        workflow_id: "fixture".into(),
        session_id: id.as_str().into(),
        manager_session_id: None,
    };
    assert!(
        provider
            .resume_session(&principal("other"), request.clone())
            .await
            .is_err()
    );
    let result = provider
        .resume_session(&principal("owner"), request)
        .await
        .unwrap();
    assert_eq!(result.status.as_deref(), Some("failed"));
    assert_eq!(reopened.load(&id).unwrap().status, SessionStatus::Failed);
    reopened
        .transaction(|tx| {
            let (outcome, terminal): (String, Option<i64>) = tx.connection().query_row(
            "SELECT outcome, terminal_at FROM workflow_inbound_receipt_state WHERE session_id=?1",
            [id.as_str()], |row| Ok((row.get(0)?, row.get(1)?)),
        ).unwrap();
            assert_eq!(outcome, "no_effect");
            assert!(terminal.is_some());
            Ok(())
        })
        .unwrap();
    drop(provider);
    drop(reopened);
    std::fs::remove_dir_all(root).unwrap();
}
