//! A container-command run that calls nothing stops before its command step and
//! is admitted for resume.
use super::*;
use noko_graphql::execution::{ExecutionProvider, ResumeSessionInput};
use noko_session::{SessionStore, StoreError};

#[tokio::test]
async fn a_call_free_container_command_run_is_claimed_and_resumable() {
    let root = FixtureRoot::new();
    for name in ["db", "app", "owner-home", "state", "work", "locks"] {
        private_directory(&root.0.join(name));
    }
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.0.join("db")).unwrap(),
    ));
    let seen = Arc::new(Observations::default());
    let factory = Arc::new(NativeDispatchFactory::new(
        Arc::new(BaseFactory(seen.clone())),
        Arc::new(FixtureHost {
            root: root.0.clone(),
            seen: seen.clone(),
        }),
    ));
    let locks = Arc::new(
        noko_retention::exec_lock::SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&root.0.join("locks"), true, None).unwrap(),
            root.0.join("runtime-message-log.sqlite"),
        ),
    );
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory, Arc::new(SystemClock))
            .with_execution_locks(locks)
            .with_direct_driver(
                DirectDriverRegistration::new("fixture-direct".into(), seen.clone()).unwrap(),
            ),
    );
    let sql = |statement: &str| {
        store
            .immediate_transaction(|tx| {
                tx.connection()
                    .execute_batch(statement)
                    .map_err(|error| StoreError::Backend(error.to_string()))
            })
            .unwrap();
    };
    // The command step cannot be admitted: no effect of it exists.
    sql(
        "CREATE TRIGGER synthetic_crash BEFORE INSERT ON workflow_attempt_proofs \
         WHEN EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=NEW.session_id) \
         BEGIN SELECT RAISE(ABORT, 'synthetic crash'); END;",
    );
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let _ = schema.execute(authorized_request("command-concrete")).await;
    sql("DROP TRIGGER synthetic_crash;");
    let id = seen.ordinary_sessions.lock().unwrap().pop().unwrap();
    let before = store.load(&id).unwrap();
    assert_eq!(before.status, noko_session::SessionStatus::Running);
    assert_eq!(before.executions.len(), 1);

    let principal = ExecutionPrincipal::for_test("fixture-owner", Scope::Operate, true);
    let _ = provider
        .resume_session(
            &principal,
            ResumeSessionInput {
                workflow_id: "native-fixture".into(),
                session_id: id.to_string(),
                manager_session_id: None,
            },
        )
        .await;
    // The fixture engine cannot start, so the command step itself fails and the
    // answer is that failure. What matters is that the resume was admitted and
    // ran exactly the command step.
    let after = store.load(&id).unwrap();
    assert_eq!(after.executions.len(), 2, "{after:?}");
    assert_eq!(after.executions[0], before.executions[0]);
    assert_eq!(after.executions[1].step_id.as_str(), "native");
    assert_eq!(
        after.status,
        noko_session::SessionStatus::Failed,
        "{after:?}"
    );
    assert!(seen.ordinary_sessions.lock().unwrap().is_empty());
}
