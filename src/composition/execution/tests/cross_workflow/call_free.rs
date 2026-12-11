//! A workflow of add-on steps that calls nothing is claimed at launch, so a
//! stopped run can be resumed.
use super::*;

const NAME: &str = "call-free-addon";
const CLAIMED: &str = "SELECT COUNT(*) FROM workflow_claim_protocol";

fn host() -> Host {
    let host = Host::new();
    let target = host.ctx.app_root.join("workflows/workflows").join(NAME);
    std::fs::create_dir_all(&target).unwrap();
    let node = |id: &str| {
        json!({"id": id, "kind": "plugin", "pluginId": "noko/json-compose", "version": "1",
               "config": {"payload": {"from": id}}})
    };
    let workflow = json!({
        "workflowId": NAME,
        "defaults": {"maxLoopIterations": 2},
        "entryStepId": "first",
        "nodes": [node("first"), node("second")],
        "steps": [
            {"id": "first", "nodeId": "first", "transitions": [{"toStepId": "second"}]},
            {"id": "second", "nodeId": "second"}
        ]
    });
    std::fs::write(target.join("workflow.json"), workflow.to_string()).unwrap();
    host
}

#[tokio::test]
async fn a_call_free_addon_run_is_claimed_and_resumable() {
    let host = host();
    let script = Arc::new(Script::default());
    // The second step cannot be admitted.
    let crash = "BEFORE INSERT ON workflow_attempt_proofs \
                 WHEN EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=NEW.session_id)";
    let id = crash_run(&host, &script, NAME, crash, &[]).await;
    let execution = host.execution(NAME, &script).await;
    assert_eq!(count(&execution, CLAIMED), 1);
    let before = load(&execution, &id);
    assert_eq!(before.executions[0].status, ExecutionStatus::Completed);

    let resumed = execution
        .resume(resume_input(NAME, &id), LaunchControls::default())
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("completed"));
    let after = load(&execution, &id);
    assert_eq!(after.status, SessionStatus::Completed);
    // The completed step did not run again.
    let steps: Vec<_> = after
        .executions
        .iter()
        .map(|entry| entry.step_id.to_string())
        .collect();
    assert_eq!(steps.iter().filter(|step| *step == "first").count(), 1);
    assert_eq!(after.executions[0], before.executions[0]);
    assert_eq!(steps.last().map(String::as_str), Some("second"));
}
