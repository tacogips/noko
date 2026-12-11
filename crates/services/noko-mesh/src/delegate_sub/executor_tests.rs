use super::*;
use noko_orchestrator::caps::{LaunchDigest, WorkflowOrigin, WorkspaceSnapshot};

#[tokio::test]
async fn queued_cancel_racing_failed_result_cleanup_releases_slot() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("private");
    let store = SubTaskStore::new(
        crate::db::open(&root.join("mesh.sqlite"), &noko_clock::SystemClock).unwrap(),
    )
    .unwrap();
    let output_path = root.join("orchestrator.sqlite");
    let output_db = noko_orchestrator::db::open(&output_path, &noko_clock::SystemClock).unwrap();
    let output = noko_orchestrator::output_ref::OutputStore::open(&root, output_db).unwrap();
    let inspect = noko_orchestrator::db::open(&output_path, &noko_clock::SystemClock).unwrap();
    inspect.connection().execute_batch("CREATE TRIGGER reject_output BEFORE INSERT ON outputs BEGIN SELECT RAISE(FAIL, 'injected failure'); END;").unwrap();
    let drone = uuid::Uuid::now_v7().try_into().unwrap();
    let task = format!("main/{drone}");
    let plan = ResolvedLaunchPlan {
        payloads: Default::default(),
        drone_id: drone,
        attempt: 1_u64.try_into().unwrap(),
        topic: "topic:test".parse().unwrap(),
        origin: WorkflowOrigin::Registered,
        definition: Value::Null,
        definition_sha256: "0".repeat(64),
        params: Value::Null,
        caps: Default::default(),
        static_valid: true,
        policy_satisfied: true,
        effective_policy: Default::default(),
        workspace: WorkspaceSnapshot::None,
        executor: Executor::Local,
        previous_outputs: vec![],
        digest: LaunchDigest("0".repeat(64)),
    };
    let ctx = super::super::SubResultContext {
        task: &task,
        target: "main",
        epoch: 1,
        now_ms: 0,
        outbox_capacity: 10,
    };
    let store = Mutex::new(store);
    let outputs = Mutex::new(output);
    let mut locked = store.lock().await;
    assert_eq!(locked.admit(&task, 1, 1).unwrap(), DelegateAck::Accepted);
    // Verify the injected failure applies to this task's actual fallback output.
    assert!(
        super::super::commit_empty_result(
            &mut locked,
            &mut *outputs.lock().await,
            &plan,
            &ctx,
            "FailedError"
        )
        .is_err()
    );
    let cleanup = finish_failed_supervision(&store, &outputs, Some(&plan), false, &ctx, 1);
    tokio::pin!(cleanup);
    // Poll the cleanup while admission is locked so cancellation wins the race.
    assert!(
        tokio::time::timeout(std::time::Duration::from_millis(10), &mut cleanup)
            .await
            .is_err()
    );
    assert!(matches!(
        locked.cancel(&task, 1, false, 1).unwrap(),
        CancelResult::CancelAck { .. }
    ));
    drop(locked);
    // A cancelled queued task must not wait for or use the output store.
    let held_output = outputs.lock().await;
    tokio::time::timeout(std::time::Duration::from_secs(1), cleanup)
        .await
        .unwrap();
    drop(held_output);
    assert_eq!(
        store.lock().await.admit("another", 1, 1).unwrap(),
        DelegateAck::Accepted
    );
    let count: i64 = inspect
        .connection()
        .query_row("SELECT COUNT(*) FROM outputs", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, 0);
}
