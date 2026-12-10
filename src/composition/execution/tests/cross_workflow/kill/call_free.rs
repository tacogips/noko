//! Real process kills (SIGKILL) inside a step of a workflow that calls nothing.
//! The run is claimed at launch, so it resumes; the step that stopped has an
//! unknown effect, so it runs again only when the operator names it.
use super::*;
use crate::composition::execution::provider::LocalResumeOverrides;

const NAME: &str = "call-free-agent";
const CHILD_TEST: &str = "composition::execution::tests::cross_workflow::kill::call_free::\
                          launch_to_be_killed_inside_the_second_step";
const UNFENCED: &str = "SELECT COUNT(*) FROM workflow_session_claims WHERE phase!='released'";
const UNSETTLED: &str = "SELECT COUNT(*) FROM workflow_attempt_proofs WHERE settled=0";

/// `first` then `second`, both agent steps.
fn host() -> Host {
    let host = Host::new();
    let workflows = host.ctx.app_root.join("workflows/workflows");
    let (source, target) = (workflows.join(WORKFLOW), workflows.join(NAME));
    std::fs::create_dir_all(target.join("nodes")).unwrap();
    for node in ["first", "second"] {
        let mut value: Value = serde_json::from_str(
            &std::fs::read_to_string(source.join("nodes/node-item.json")).unwrap(),
        )
        .unwrap();
        value["id"] = json!(node);
        std::fs::write(
            target.join(format!("nodes/node-{node}.json")),
            value.to_string(),
        )
        .unwrap();
    }
    let workflow = json!({
        "workflowId": NAME,
        "defaults": {"maxLoopIterations": 2, "nodeTimeoutMs": 60000},
        "entryStepId": "first",
        "nodes": [
            {"id": "first", "nodeFile": "nodes/node-first.json"},
            {"id": "second", "nodeFile": "nodes/node-second.json"}
        ],
        "steps": [
            {"id": "first", "nodeId": "first", "transitions": [{"toStepId": "second"}]},
            {"id": "second", "nodeId": "second"}
        ]
    });
    std::fs::write(target.join("workflow.json"), workflow.to_string()).unwrap();
    host
}

fn hang_in_second(root: &Path) -> Arc<Script> {
    Arc::new(Script {
        hanging: Some(("second", root.join(MARKER))),
        ..Default::default()
    })
}

/// Runs only inside the process that is killed: the second step never returns.
#[tokio::test]
async fn launch_to_be_killed_inside_the_second_step() {
    if let Some(root) = child_root() {
        launch_until_killed(root.clone(), NAME, hang_in_second(&root)).await;
    }
}

/// Kill a launch inside its second step; return the root and the interrupted
/// attempt as the dead process left them.
async fn interrupted_run(host: &Host) -> (SessionId, String, SessionSnapshot) {
    let marker = host.root.join(MARKER);
    kill_when(host, spawn(host, CHILD_TEST), || marker.is_file()).await;
    let execution = host.execution(NAME, &Arc::new(Script::default())).await;
    let root = SessionId::new(std::fs::read_to_string(&marker).unwrap()).unwrap();
    let before = load(&execution, &root);
    assert_eq!(before.status, SessionStatus::Running);
    let steps: Vec<_> = before
        .executions
        .iter()
        .map(|entry| (entry.step_id.to_string(), entry.status))
        .collect();
    assert_eq!(
        steps,
        [
            ("first".to_owned(), ExecutionStatus::Completed),
            ("second".to_owned(), ExecutionStatus::Running)
        ]
    );
    // Claimed at launch: the dead process left its claim and attempt behind.
    assert_eq!(
        count(&execution, "SELECT COUNT(*) FROM workflow_claim_protocol"),
        1
    );
    assert_eq!(count(&execution, UNFENCED), 1);
    assert_eq!(count(&execution, UNSETTLED), 1);
    let attempt = before.executions[1].execution_id.to_string();
    (root, attempt, before)
}

#[tokio::test]
async fn resume_after_a_process_kill_inside_a_call_free_step_refuses_to_guess() {
    let host = host();
    let (root, attempt, before) = interrupted_run(&host).await;
    let script = Arc::new(Script::default());
    let execution = host.execution(NAME, &script).await;
    for acknowledged in [vec![], vec!["another-execution".to_owned()]] {
        let rejection = execution
            .resume_with_overrides(
                resume_input(NAME, &root),
                LocalResumeOverrides {
                    acknowledge_interrupted: acknowledged,
                    ..Default::default()
                },
                LaunchControls::default(),
            )
            .await
            .err()
            .expect("a step with an unknown effect must not run again by itself");
        assert_eq!(rejection.code, "INTERRUPTED_STEP_UNKNOWN_EFFECT");
        for part in [
            "step 'second'",
            attempt.as_str(),
            "--acknowledge-interrupted",
            "--cancel-interrupted",
        ] {
            assert!(rejection.message.contains(part), "{}", rejection.message);
        }
        assert!(script.steps().is_empty(), "{:?}", script.steps());
        assert_eq!(load(&execution, &root), before);
        assert_eq!(count(&execution, UNSETTLED), 1);
    }
}

#[tokio::test]
async fn an_acknowledged_rerun_of_the_interrupted_call_free_step_completes_the_run() {
    let host = host();
    let (root, attempt, before) = interrupted_run(&host).await;
    let script = Arc::new(Script::default());
    let execution = host.execution(NAME, &script).await;
    let resumed = execution
        .resume_with_overrides(
            resume_input(NAME, &root),
            LocalResumeOverrides {
                acknowledge_interrupted: vec![attempt.clone()],
                ..Default::default()
            },
            LaunchControls::default(),
        )
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("completed"));
    // Only the interrupted step ran again.
    assert_eq!(script.steps(), ["second"]);
    let after = load(&execution, &root);
    assert_eq!(after.status, SessionStatus::Completed);
    assert_eq!(after.executions[0], before.executions[0]);
    let kept = &after.executions[1];
    assert_eq!(kept.execution_id.as_str(), attempt);
    assert_eq!(kept.status, ExecutionStatus::Cancelled);
    assert!(
        kept.metadata
            .get(noko_session::INTERRUPTION_ACKNOWLEDGEMENT_KEY)
            .is_some()
    );
    assert_eq!(after.executions[2].status, ExecutionStatus::Completed);
    let lineage = serde_json::to_string(&after.recovery_lineage).unwrap();
    assert!(lineage.contains(&attempt), "{lineage}");
    assert_eq!(count(&execution, UNFENCED), 0);
    assert_eq!(count(&execution, UNSETTLED), 0);
}

#[tokio::test]
async fn stopping_an_interrupted_call_free_run_cancels_it() {
    let host = host();
    let (root, _, _) = interrupted_run(&host).await;
    let script = Arc::new(Script::default());
    let execution = host.execution(NAME, &script).await;
    let stopped = execution
        .stop(NAME, &root)
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(stopped.status.as_deref(), Some("cancelled"));
    assert_eq!(load(&execution, &root).status, SessionStatus::Cancelled);
    assert_eq!(count(&execution, UNFENCED), 0);
    let resumed = execution
        .resume(resume_input(NAME, &root), LaunchControls::default())
        .await
        .unwrap();
    assert_eq!(resumed.status.as_deref(), Some("cancelled"));
    assert!(script.steps().is_empty());
}
