//! An advisory failure on the last branch node before the join.
use super::*;
use noko_session::ExecutionStatus;

fn children(store: &SqliteStore) -> Vec<SessionSnapshot> {
    noko_session::NestedInvocationStore::list_by_parent(store, &session())
        .unwrap()
        .iter()
        .map(|entry| store.load(&entry.reservation.child_session_id).unwrap())
        .collect()
}

fn advisory_last(extra: Value) -> Fixture {
    let mut fixture = fixture(
        json!([{"name":"a", "paths":["a"], "fail":true}, {"name":"b", "paths":["b"]}]),
        json!({"pathsFrom":"/paths"}),
        extra,
    );
    fixture.driver.advisory_last = true;
    fixture
}

fn assert_branch_stopped_before_the_join(store: &SqliteStore, parent: &SessionSnapshot) {
    assert_eq!(parent.status, SessionStatus::Completed);
    let join = join(parent);
    assert_eq!(join["allBranchesCompleted"], true, "{join}");
    assert_eq!(join["branches"][0]["output"], json!({}), "{join}");
    assert_eq!(join["branches"][1]["output"], json!({"ok":"b"}), "{join}");
    assert_eq!(&readback(store, parent), join);
    for child in children(store) {
        assert_eq!(child.status, SessionStatus::Completed);
        assert_eq!(child.executions.len(), 1, "the join ran inside a branch");
    }
    assert_eq!(
        children(store)
            .iter()
            .filter(|child| child.executions[0].status == ExecutionStatus::Failed)
            .count(),
        1
    );
}

#[tokio::test]
async fn advisory_failure_before_the_join_completes_the_branch() {
    for extra in [json!({}), json!({"failurePolicy":"collect-all"})] {
        let fixture = advisory_last(extra);
        let (store, result) = run(&fixture, false, false).await;
        let parent = result.unwrap();
        assert_branch_stopped_before_the_join(&store, &parent);
    }
}

#[tokio::test]
async fn advisory_failure_before_the_join_survives_an_interrupted_join() {
    let fixture = advisory_last(json!({}));
    assert!(run(&fixture, false, true).await.1.is_err());
    let (store, result) = run(&fixture, true, false).await;
    let parent = result.unwrap();
    assert_branch_stopped_before_the_join(&store, &parent);
    assert_eq!(fixture.driver.work.load(Ordering::SeqCst), 2);
}
