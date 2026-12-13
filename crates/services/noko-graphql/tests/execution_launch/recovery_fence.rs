use super::*;
use noko_graphql::execution::ResumeSessionInput;
use noko_sqlitex::turso::params;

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
        let protocol: i64 = tx.connection().query_row("SELECT count(*) FROM workflow_claim_protocol WHERE session_id=?1", params![id.as_str()], |row| row.get(0)).unwrap();
        let reserved: i64 = tx.connection().query_row("SELECT count(*) FROM workflow_session_claims WHERE session_id=?1 AND generation='crash-generation' AND phase='reserved'", params![id.as_str()], |row| row.get(0)).unwrap();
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
            params![id.as_str()], |row| Ok((row.get(0)?, row.get(1)?)),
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

#[tokio::test]
async fn graphql_resume_imported_riela_reports_typed_diagnostic_without_mutation() {
    use async_graphql::{EmptySubscription, Request, Schema};
    use noko_graphql::execution::{ExecutionMutation, ExecutionQuery};

    let root = std::env::temp_dir().join(format!("noko-riela-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.canonicalize().unwrap();
    let locks = path.join("locks");
    std::fs::create_dir(&locks).unwrap();
    let registry = Arc::new(
        noko_retention::exec_lock::SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&locks, true, None).unwrap(),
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
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory, clock).with_execution_locks(registry),
    );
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
    snapshot.status = SessionStatus::Suspended;
    snapshot.metadata["rielaSession"] = json!({"sessionId": id.as_str()});
    store
        .create_owned_snapshot(&snapshot, "owner", "trusted")
        .unwrap();
    let api = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider),
        EmptySubscription,
    )
    .finish();
    let query = format!(
        "mutation {{ resumeSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}) {{ sessionId }} }}",
        id.as_str()
    );
    let result = api
        .execute(Request::new(query.clone()).data(principal("owner")))
        .await;
    assert_eq!(
        result.errors[0].extensions.as_ref().unwrap().get("code"),
        Some(&async_graphql::Value::from(
            "IMPORTED_RIELA_RESUME_UNSUPPORTED"
        ))
    );
    assert_eq!(store.load(&id).unwrap(), snapshot);
    let other = api
        .execute(Request::new(query).data(principal("other")))
        .await;
    assert_eq!(
        other.errors[0].extensions.as_ref().unwrap().get("code"),
        Some(&async_graphql::Value::from("SESSION_CONTROL_UNAVAILABLE"))
    );
    drop(api);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}
