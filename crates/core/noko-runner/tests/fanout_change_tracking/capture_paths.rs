//! Capture and reduction paths around individual branch nodes.
use super::*;

#[tokio::test]
async fn rejected_pre_node_capture_fails_the_branch_without_an_attempt() {
    // The dependency outgrows the dependent's selection before it starts.
    let fixture = fixture(
        json!([
            {"name":"a", "deps":[], "paths":["docs"], "grow":"tools"},
            {"name":"b", "deps":["a"], "paths":["tools"]}
        ]),
        json!({"pathsFrom":"/paths"}),
        json!({"failurePolicy":"collect-partial",
            "dependencies":{"branchIdFrom":"/name", "dependsOnFrom":"/deps"}}),
    );
    let (store, result) = run(&fixture, false, false).await;
    let parent = result.unwrap();
    assert_eq!(parent.status, SessionStatus::Completed);
    assert_eq!(fixture.driver.work.load(Ordering::SeqCst), 1);
    let join = join(&parent);
    assert_eq!(&readback(&store, &parent), join);
    assert_eq!(join["failedBranches"][0]["failureKind"], "policyBlocked");
    let failures = join["changeEvidence"]["captureFailures"]
        .as_array()
        .unwrap();
    assert!(
        failures.iter().any(|failure| failure["branchId"] == "b"
            && failure["node"] == "work"
            && failure["phase"] == "before-node"
            && failure["root"] == "tools"),
        "{failures:?}"
    );
    let children: Vec<SessionSnapshot> =
        noko_session::NestedInvocationStore::list_by_parent(&store, &session())
            .unwrap()
            .iter()
            .map(|entry| store.load(&entry.reservation.child_session_id).unwrap())
            .collect();
    let rejected = children
        .iter()
        .find(|child| child.status == SessionStatus::Failed)
        .unwrap();
    assert_eq!(rejected.failure_kind, Some(FailureKind::PolicyBlocked));
    assert!(rejected.executions.is_empty());
}

#[tokio::test]
async fn advisory_failure_still_records_the_post_node_snapshot() {
    let mut fixture = fixture(
        json!([{"name":"a", "paths":["a"], "writes":{"a/file":"x"}, "fail":true}]),
        json!({"pathsFrom":"/paths"}),
        json!({}),
    );
    fixture.driver.advisory = true;
    let parent = run(&fixture, false, false).await.1.unwrap();
    assert_eq!(parent.status, SessionStatus::Completed);
    let records = records(&join(&parent)["changeEvidence"]);
    let labels: Vec<_> = records
        .iter()
        .map(|record| record["stepId"].as_str().unwrap())
        .collect();
    assert_eq!(
        labels,
        [
            "fanout-dispatch",
            "before:work",
            "after:work",
            "before:tail",
            "after:tail"
        ]
    );
    assert!(records[2]["files"]["a/file"].is_object());
}

#[tokio::test]
async fn rejected_capture_after_an_advisory_failure_fails_the_branch() {
    let mut fixture = fixture(
        json!([{"name":"a", "paths":["tools"], "grow":"tools", "fail":true}]),
        json!({"pathsFrom":"/paths"}),
        json!({"failurePolicy":"collect-partial"}),
    );
    fixture.driver.advisory = true;
    let parent = run(&fixture, false, false).await.1.unwrap();
    let join = join(&parent);
    assert_eq!(join["branches"][0]["failureKind"], "policyBlocked");
    assert_eq!(
        join["changeEvidence"]["captureFailures"][0]["phase"],
        "after-node"
    );
}

#[tokio::test]
async fn artifact_roots_selected_per_item_report_manifest_drift() {
    let fixture = fixture(
        json!([
            {"name":"a", "paths":["docs"], "artifacts":["cache"], "writes":{"cache/a":"1"}},
            {"name":"b", "paths":["docs"], "artifacts":["cache"], "writes":{"cache/b":"2"}}
        ]),
        json!({"pathsFrom":"/paths", "artifactRootsFrom":"/artifacts"}),
        json!({}),
    );
    let (store, result) = run(&fixture, false, false).await;
    let parent = result.unwrap();
    assert_eq!(parent.status, SessionStatus::Completed);
    assert_eq!(&readback(&store, &parent), join(&parent));
    let evidence = &join(&parent)["changeEvidence"];
    assert_eq!(evidence["complete"], true, "{evidence}");
    assert!(
        evidence["observations"]
            .as_array()
            .unwrap()
            .iter()
            .any(|o| o["branchId"] == "0" && o["selection"] == "artifact"),
        "{evidence}"
    );
    assert!(records(evidence)[2]["artifacts"]["cache"].is_object());
}

#[tokio::test]
async fn incomplete_reduction_fails_a_collect_all_join() {
    let fixture = fixture(
        json!([
            {"name":"first", "paths":["tools"]},
            {"name":"second", "paths":["docs"], "grow":"tools"}
        ]),
        json!({"pathsFrom":"/paths"}),
        json!({"failurePolicy":"collect-all"}),
    );
    let (store, result) = run(&fixture, false, false).await;
    let parent = result.unwrap();
    assert_eq!(parent.status, SessionStatus::Failed);
    assert_eq!(parent.failure_kind, Some(FailureKind::FanoutDispatchFailed));
    let reason = parent.executions[0].failure_reason.as_deref().unwrap();
    assert!(
        reason.contains("fanout change evidence reduction failed"),
        "{reason}"
    );
    assert_eq!(&readback(&store, &parent), join(&parent));
}
