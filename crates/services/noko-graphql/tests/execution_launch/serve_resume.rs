use super::resume_fixture_support as support;
use super::*;
use noko_graphql::execution::{LaunchControls, ResumeSessionInput};
use noko_retention::exec_lock::SessionExecutionLockRegistry;

#[tokio::test]
async fn system_resume_uses_local_owner_and_reports_admission() {
    let root = std::env::temp_dir().join(format!("noko-system-resume-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let factory = Arc::new(support::FixtureFactory {
        driver: Arc::new(support::Driver {
            signal: Mutex::new(None),
            wait: false,
        }),
        clock,
        local: false,
    });
    let provider = support::provider(store.clone(), factory.clone(), registry.clone());
    let owner = ExecutionPrincipal::for_test(noko_workflow::LOCAL_OWNER, Scope::Admin, true);
    let mut request = input();
    request.max_steps = Some(3);
    let completed = provider.execute_workflow(&owner, request).await.unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(
            &SessionId::new(completed.session_id).unwrap(),
            owner.id(),
        )
        .unwrap()
        .unwrap();
    let suspended = support::suspend_as(
        &store,
        &registry,
        &factory,
        loaded.snapshot,
        &loaded.admission.unwrap(),
        owner.id(),
    )
    .await;
    let (sender, receiver) = oneshot::channel();
    let result = provider
        .resume_controlled(
            &owner,
            ResumeSessionInput {
                workflow_id: "fixture".into(),
                session_id: suspended.session_id.to_string(),
                manager_session_id: None,
            },
            LaunchControls {
                session_started: Some(sender),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert!(result.result.accepted);
    assert_eq!(receiver.await.unwrap(), suspended.session_id.to_string());
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn serve_launch_admission_is_atomic_and_direct_launch_is_excluded() {
    let root = std::env::temp_dir().join(format!("noko-serve-admission-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.canonicalize().unwrap();
    let locks = path.join("locks");
    std::fs::create_dir(&locks).unwrap();
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&locks, true, None).unwrap(),
        path.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&path).unwrap()));
    let factory = Arc::new(support::FixtureFactory {
        driver: Arc::new(support::Driver {
            signal: Mutex::new(None),
            wait: false,
        }),
        clock: Arc::new(SystemClock),
        local: false,
    });
    let provider = support::provider(store.clone(), factory, registry);
    let owner = ExecutionPrincipal::for_test(noko_workflow::LOCAL_OWNER, Scope::Admin, true);
    let direct = provider.execute_workflow(&owner, input()).await.unwrap();
    assert!(
        !store
            .is_serve_admitted(&SessionId::new(&direct.session_id).unwrap())
            .unwrap()
    );
    let serve = provider
        .execute_serve_workflow_with_options(
            &owner,
            input(),
            Default::default(),
            Default::default(),
        )
        .await
        .unwrap();
    assert!(
        store
            .is_serve_admitted(&SessionId::new(&serve.session_id).unwrap())
            .unwrap()
    );
    store.transaction(|tx| {
        tx.connection().execute_batch("CREATE TRIGGER fail_test_admission BEFORE INSERT ON workflow_serve_admissions BEGIN SELECT RAISE(ABORT, 'test'); END;")
            .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        Ok(())
    }).unwrap();
    let before = store
        .transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT COUNT(*) FROM workflow_runtime_snapshots",
                    [],
                    |row| row.get::<_, i64>(0),
                )
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .unwrap();
    assert!(
        provider
            .execute_serve_workflow_with_options(
                &owner,
                input(),
                Default::default(),
                Default::default()
            )
            .await
            .is_err()
    );
    let after = store
        .transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT COUNT(*) FROM workflow_runtime_snapshots",
                    [],
                    |row| row.get::<_, i64>(0),
                )
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .unwrap();
    assert_eq!(before, after);
    std::fs::remove_dir_all(root).unwrap();
}
