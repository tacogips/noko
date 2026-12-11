//! Calls from gate steps and local branches, add-on steps, inherited limits and
//! the delivered transition label.
use super::*;
use noko_graphql::execution::ExecuteWorkflowInput;

const RECEIPTS: &str = "SELECT COUNT(*) FROM workflow_review_receipts";
/// A gate output is staged, but its receipt cannot commit.
const BEFORE_RECEIPT: &str = "BEFORE INSERT ON workflow_review_receipts";
const SESSIONS: &str = "SELECT COUNT(*) FROM workflow_execution_owners";

fn accepted() -> Value {
    json!({"decision": "accepted", "findings": []})
}

fn again(value: bool) -> Value {
    json!({"when": {"again": value}, "payload": {}})
}

async fn completed(name: &str, script: Script) -> (Host, Arc<Script>, LocalExecution, SessionId) {
    let host = Host::new();
    let script = Arc::new(script);
    let execution = host.execution(name, &script).await;
    let id = SessionId::new(launch(&execution, name).await.unwrap()).unwrap();
    let root = load(&execution, &id);
    assert_eq!(
        root.status,
        SessionStatus::Completed,
        "{:?}",
        root.executions
    );
    (host, script, execution, id)
}

async fn resume(execution: &LocalExecution, name: &str, id: &SessionId) {
    let resumed = execution
        .resume(resume_input(name, id), LaunchControls::default())
        .await
        .unwrap_or_else(|rejection| panic!("{}", rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("completed"));
}

#[tokio::test]
async fn a_call_may_resume_its_own_step_and_carries_its_label() {
    let (_host, script, execution, id) = completed(
        "xwf-selfres",
        Script {
            sequences: [("start", vec![again(true), again(false)])].into(),
            ..Default::default()
        },
    )
    .await;
    assert_eq!(
        script.steps(),
        ["start", "work", "finish", "start", "after"]
    );
    let root = load(&execution, &id);
    let call = root
        .messages
        .iter()
        .find(|message| message.to_step_id.as_str() == "start")
        .unwrap();
    assert_eq!(call.transition_condition.as_deref(), Some("again"));
    let input = noko_session::resolve_prompt_input(&root, &call.to_step_id).unwrap();
    assert!(
        input
            .to_string()
            .contains(r#""transitionCondition":"again""#)
    );
    // A local direct message carries the label of its transition too.
    let local = root
        .messages
        .iter()
        .find(|message| message.to_step_id.as_str() == "after")
        .unwrap();
    assert_eq!(local.transition_condition.as_deref(), Some("!(again)"));
}

/// A gate call that cannot be settled fails the caller and still records the
/// review receipt, as Riela records the gate result before it dispatches.
#[tokio::test]
async fn an_unsettled_gate_call_records_its_review_receipt() {
    const BEFORE_CALLEE_SETTLEMENT: &str = "BEFORE UPDATE ON workflow_attempt_proofs \
         WHEN NEW.session_id LIKE 'fanout-%' AND NEW.settled=1";
    let host = Host::new();
    let script = Arc::new(Script {
        replies: [("start", accepted())].into(),
        ..Default::default()
    });
    let before = ["start", "work"];
    let name = "xwf-gate-caller";
    let id = crash_run(&host, &script, name, BEFORE_CALLEE_SETTLEMENT, &before).await;
    let execution = host.execution(name, &script).await;
    assert_eq!(count(&execution, RECEIPTS), 0);
    resume_refused(&execution, name, &id).await;
    assert_eq!(script.steps(), before);
    assert_eq!(count(&execution, RECEIPTS), 1);
    let root = load(&execution, &id);
    let receipt = execution
        .store
        .store
        .review_receipt(&id, &root.executions[0].execution_id)
        .unwrap();
    assert!(receipt.is_some(), "{root:?}");
}

#[tokio::test]
async fn a_review_gate_step_calls_a_workflow() {
    let (_host, script, execution, _) = completed(
        "xwf-gate-caller",
        Script {
            replies: [("start", accepted())].into(),
            ..Default::default()
        },
    )
    .await;
    assert_eq!(script.steps(), ["start", "work", "finish", "after"]);
    assert_eq!(count(&execution, RECEIPTS), 1);
}

async fn gate_crash_and_resume(name: &str, gate: &'static str, before: &[&str], all: &[&str]) {
    let host = Host::new();
    let script = Arc::new(Script {
        replies: [(gate, accepted())].into(),
        ..Default::default()
    });
    let id = crash_run(&host, &script, name, BEFORE_RECEIPT, before).await;
    let execution = host.execution(name, &script).await;
    resume(&execution, name, &id).await;
    // No step is repeated after the crash.
    assert_eq!(script.steps(), all);
    assert_eq!(count(&execution, RECEIPTS), 1);
    assert_eq!(count(&execution, SESSIONS), 2);
}

#[tokio::test]
async fn resume_publishes_the_call_of_a_staged_review_gate() {
    gate_crash_and_resume(
        "xwf-gate-caller",
        "start",
        &["start", "work", "finish"],
        &["start", "work", "finish", "after"],
    )
    .await;
}

#[tokio::test]
async fn resume_refuses_a_callee_holding_a_staged_review() {
    let host = Host::new();
    let script = Arc::new(Script {
        replies: [("work", accepted())].into(),
        ..Default::default()
    });
    let before = ["open", "work"];
    let id = crash_run(&host, &script, "xwf-gate-outer", BEFORE_RECEIPT, &before).await;
    let execution = host.execution("xwf-gate-outer", &script).await;
    resume_refused(&execution, "xwf-gate-outer", &id).await;
    assert_eq!(script.steps(), before);
    assert_eq!(count(&execution, RECEIPTS), 0);
}

fn items() -> Script {
    Script {
        replies: [("split", json!({"items": ["a", "b"]}))].into(),
        ..Default::default()
    }
}

#[tokio::test]
async fn a_branch_step_calls_a_workflow_that_resumes_at_the_join() {
    let (_host, script, execution, id) = completed("xwf-branch-join", items()).await;
    assert_eq!(
        script.steps(),
        [
            "split", "item", "work", "finish", "item", "work", "finish", "merge"
        ]
    );
    let root = load(&execution, &id);
    let join = delivery(&root, "merge");
    let branches = join["fanoutJoin"]["branches"].as_array().unwrap();
    assert_eq!(branches.len(), 2);
    for branch in branches {
        assert_eq!(
            branch["output"]["_rielaCrossWorkflow"]["workflowId"],
            "xwf-callee"
        );
    }
}

#[tokio::test]
async fn a_branch_call_resumes_inside_its_branch() {
    let (_host, script, _, _) = completed("xwf-branch-mid", items()).await;
    assert_eq!(
        script.steps(),
        [
            "split", "item", "work", "finish", "polish", "item", "work", "finish", "polish",
            "merge"
        ]
    );
}

async fn launch_with(
    execution: &LocalExecution,
    name: &str,
    set: impl FnOnce(&mut ExecuteWorkflowInput),
) -> SessionId {
    let mut launch = input();
    launch.workflow_name = name.into();
    launch.runtime_variables = WorkflowJsonObject::new(json!({"workflowInput":{}}));
    set(&mut launch);
    let payload = execution
        .launch(launch, LaunchControls::default())
        .await
        .unwrap_or_else(|rejection| panic!("{}", rejection.message));
    SessionId::new(payload.session_id).unwrap()
}

#[tokio::test]
async fn max_steps_bounds_the_callee() {
    let host = Host::new();
    let script = Arc::new(Script::default());
    let execution = host.execution("xwf-caller", &script).await;
    let id = launch_with(&execution, "xwf-caller", |input| input.max_steps = Some(1)).await;
    assert_eq!(script.steps(), ["start", "work"]);
    let child = load(&execution, &script.session_of("work"));
    assert_eq!(child.failure_kind, Some(FailureKind::BudgetExceeded));
    assert_eq!(load(&execution, &id).status, SessionStatus::Failed);
}

#[tokio::test]
async fn max_loop_iterations_applies_to_the_callee() {
    let looping = || {
        Arc::new(Script {
            sequences: [(
                "work",
                vec![
                    again(true),
                    again(true),
                    again(true),
                    again(true),
                    again(false),
                ],
            )]
            .into(),
            ..Default::default()
        })
    };
    let host = Host::new();
    let script = looping();
    let execution = host.execution("xwf-loop-caller", &script).await;
    let id = launch_with(&execution, "xwf-loop-caller", |_| {}).await;
    // The default loop guard steers the callee to its terminal step instead.
    assert_eq!(script.steps(), ["start", "work", "finish", "after"]);
    assert_eq!(load(&execution, &id).status, SessionStatus::Completed);

    let host = Host::new();
    let script = looping();
    let execution = host.execution("xwf-loop-caller", &script).await;
    let id = launch_with(&execution, "xwf-loop-caller", |input| {
        input.max_loop_iterations = Some(8);
    })
    .await;
    assert_eq!(load(&execution, &id).status, SessionStatus::Completed);
    assert_eq!(script.steps().len(), 8);
}

#[tokio::test]
async fn add_on_steps_run_in_a_caller_and_its_callee() {
    let (_host, script, execution, id) = completed("xwf-addon-caller", Script::default()).await;
    assert_eq!(script.steps(), ["start", "finish"]);
    assert_eq!(count(&execution, SESSIONS), 2);
    assert_eq!(load(&execution, &id).executions.len(), 3);

    // The callee add-on step has run; its agent step cannot be admitted.
    let host = Host::new();
    let script = Arc::new(Script::default());
    let id = crash_run(
        &host,
        &script,
        "xwf-addon-caller",
        "BEFORE INSERT ON workflow_attempt_proofs \
         WHEN NEW.session_id LIKE 'fanout-%' \
         AND EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=NEW.session_id)",
        &["start"],
    )
    .await;
    let execution = host.execution("xwf-addon-caller", &script).await;
    resume_refused(&execution, "xwf-addon-caller", &id).await;
    assert_eq!(script.steps(), ["start"]);
}
