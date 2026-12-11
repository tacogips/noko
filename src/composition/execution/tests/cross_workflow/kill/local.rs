//! Crash resume of a local fanout in a workflow that calls no other workflow and
//! has no array-gather step.
use super::*;
use crate::composition::execution::provider::LocalResumeOverrides;

const NAME: &str = "local-fanout";
const BETWEEN_TEST: &str = "composition::execution::tests::cross_workflow::kill::local::\
                            resume_after_a_process_kill_between_branches_runs_the_queued_siblings";
const INSIDE_TEST: &str = "composition::execution::tests::cross_workflow::kill::local::\
                           resume_after_a_process_kill_inside_a_branch_runs_nothing_again";

/// The second branch attempt never leaves its admission transaction: the first
/// branch has finished, and no other branch has an effect.
const STALL_SECOND_BRANCH: &str = "CREATE TRIGGER synthetic_stall BEFORE INSERT ON \
     workflow_attempt_proofs WHEN NEW.session_id LIKE 'fanout-%' \
     AND EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id LIKE 'fanout-%') \
     BEGIN SELECT (WITH RECURSIVE spin(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM spin) \
     SELECT count(*) FROM spin); END;";

/// `split` fans out to `item` one branch at a time and joins at `merge`.
fn host() -> Host {
    let host = Host::new();
    let workflows = host.ctx.app_root.join("workflows/workflows");
    let (source, target) = (workflows.join(WORKFLOW), workflows.join(NAME));
    std::fs::create_dir_all(target.join("nodes")).unwrap();
    for node in ["split", "item", "merge"] {
        let file = format!("nodes/node-{node}.json");
        std::fs::copy(source.join(&file), target.join(&file)).unwrap();
    }
    let mut workflow: Value =
        serde_json::from_str(&std::fs::read_to_string(source.join("workflow.json")).unwrap())
            .unwrap();
    workflow["workflowId"] = json!(NAME);
    workflow["steps"][1]["transitions"] = json!([{"toStepId": "merge"}]);
    std::fs::write(target.join("workflow.json"), workflow.to_string()).unwrap();
    host
}

fn replies() -> Arc<Script> {
    Arc::new(Script {
        replies: split(),
        ..Default::default()
    })
}

async fn resume_completes(host: &Host, root: &SessionId) -> (LocalExecution, Vec<String>) {
    let script = replies();
    let execution = host.execution(NAME, &script).await;
    let resumed = execution
        .resume(resume_input(NAME, root), LaunchControls::default())
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("completed"));
    assert_eq!(resumed.lineage.unwrap().entry_mode, "resume");
    let caller = load(&execution, root);
    assert_eq!(caller.status, SessionStatus::Completed);
    assert!(caller.recovery_lineage.is_some());
    let join = delivery(&caller, "merge");
    assert_eq!(join["fanoutJoin"]["branches"].as_array().unwrap().len(), 3);
    let branches = children(&execution, root);
    assert_eq!(branches.len(), 3);
    for branch in &branches {
        assert_eq!(branch.status, SessionStatus::Completed);
        assert_eq!(branch.executions.len(), 1);
    }
    let steps = script.steps();
    (execution, steps)
}

#[tokio::test]
async fn resume_after_a_process_kill_between_branches_runs_the_queued_siblings() {
    if let Some(root) = child_root() {
        return launch_until_killed(root, NAME, replies()).await;
    }
    let host = host();
    let execution = host.execution(NAME, &replies()).await;
    sql(&execution, STALL_SECOND_BRANCH);
    let finished = "SELECT COUNT(*) FROM workflow_attempt_proofs \
                    WHERE session_id LIKE 'fanout-%' AND settled=1";
    let reader = |query: &str| -> i64 {
        execution
            .store
            .store
            .transaction(|tx| {
                tx.connection()
                    .query_row(query, [], |row| row.get(0))
                    .map_err(|error| StoreError::Backend(error.to_string()))
            })
            .unwrap()
    };
    // The stalled transaction is the only writer that never releases the store.
    let stalled = || {
        reader(finished) == 1
            && execution
                .store
                .store
                .immediate_transaction(|_| Ok::<(), StoreError>(()))
                .is_err()
    };
    kill_when(&host, spawn(&host, BETWEEN_TEST), stalled).await;
    sql(&execution, "DROP TRIGGER synthetic_stall;");

    let root = only_session(&execution, NAME);
    assert_eq!(load(&execution, &root).status, SessionStatus::Running);
    let before = children(&execution, &root);
    assert_eq!(before.len(), 3);
    assert_eq!(before[0].status, SessionStatus::Completed);
    assert!(before[1].executions.is_empty() && before[2].executions.is_empty());
    drop(execution);

    let (execution, steps) = resume_completes(&host, &root).await;
    // Neither the source step nor the finished branch ran again.
    assert_eq!(steps, ["item", "item", "merge"]);
    assert_eq!(children(&execution, &root)[0], before[0]);
}

/// Kill a launch inside its second branch; return the root, the interrupted
/// execution and the branch sessions as the dead process left them.
async fn interrupted_run(host: &Host) -> (SessionId, String, Vec<SessionSnapshot>) {
    let marker = host.root.join(MARKER);
    kill_when(host, spawn(host, INSIDE_TEST), || marker.is_file()).await;
    let execution = host.execution(NAME, &replies()).await;
    let interrupted = SessionId::new(std::fs::read_to_string(&marker).unwrap()).unwrap();
    let root = load(&execution, &interrupted).root_session_id;
    let before = children(&execution, &root);
    assert_eq!(before.len(), 3);
    assert_eq!(before[0].status, SessionStatus::Completed);
    assert_eq!(before[1].session_id, interrupted);
    assert_eq!(before[1].status, SessionStatus::Running);
    assert!(before[2].executions.is_empty());
    let attempt = before[1].executions[0].execution_id.to_string();
    (root, attempt, before)
}

#[tokio::test]
async fn resume_after_a_process_kill_inside_a_branch_runs_nothing_again() {
    if let Some(root) = child_root() {
        let script = Arc::new(Script {
            replies: split(),
            hanging: Some(("item", root.join(MARKER))),
            returns_before_hanging: 1,
            ..Default::default()
        });
        return launch_until_killed(root, NAME, script).await;
    }
    let host = host();
    let (root, attempt, before) = interrupted_run(&host).await;
    let script = replies();
    let execution = host.execution(NAME, &script).await;
    // The effect of the interrupted attempt is unknown, so it is not repeated
    // and nothing after it runs. A second resume answers the same way, and so
    // does an acknowledgement that does not name the interrupted execution.
    for acknowledged in [vec![], vec![], vec!["another-execution".to_owned()]] {
        let overrides = LocalResumeOverrides {
            acknowledge_interrupted: acknowledged,
            ..Default::default()
        };
        let rejection = execution
            .resume_with_overrides(
                resume_input(NAME, &root),
                overrides,
                LaunchControls::default(),
            )
            .await
            .err()
            .expect("an uncertain branch must not be driven again");
        assert_eq!(rejection.code, "INTERRUPTED_STEP_UNKNOWN_EFFECT");
        for part in [
            "step 'item'",
            attempt.as_str(),
            before[1].session_id.as_str(),
            "--acknowledge-interrupted",
            "--cancel-interrupted",
        ] {
            assert!(rejection.message.contains(part), "{}", rejection.message);
        }
        assert!(script.steps().is_empty(), "{:?}", script.steps());
        assert_eq!(load(&execution, &root).status, SessionStatus::Running);
        assert_eq!(children(&execution, &root), before);
    }
}

#[tokio::test]
async fn an_acknowledged_rerun_of_the_interrupted_branch_completes_the_run() {
    let host = host();
    let (root, attempt, before) = interrupted_run(&host).await;
    let script = replies();
    let execution = host.execution(NAME, &script).await;
    let overrides = LocalResumeOverrides {
        acknowledge_interrupted: vec![attempt.clone()],
        ..Default::default()
    };
    let resumed = execution
        .resume_with_overrides(
            resume_input(NAME, &root),
            overrides,
            LaunchControls::default(),
        )
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("completed"));
    // The interrupted branch and the queued one ran; nothing else did.
    assert_eq!(script.steps(), ["item", "item", "merge"]);
    let caller = load(&execution, &root);
    assert_eq!(caller.status, SessionStatus::Completed);
    let lineage = serde_json::to_string(&caller.recovery_lineage).unwrap();
    assert!(lineage.contains(&attempt), "{lineage}");
    let branches = children(&execution, &root);
    assert_eq!(branches[0], before[0]);
    let rerun = &branches[1];
    assert_eq!(rerun.status, SessionStatus::Completed);
    assert_eq!(rerun.executions.len(), 2);
    assert_eq!(rerun.executions[0].execution_id.as_str(), attempt);
    assert_eq!(rerun.executions[0].status, ExecutionStatus::Cancelled);
    assert!(
        rerun.executions[0]
            .metadata
            .get(noko_session::INTERRUPTION_ACKNOWLEDGEMENT_KEY)
            .is_some(),
        "{:?}",
        rerun.executions[0]
    );
    assert_eq!(count(&execution, UNFENCED), 0);
}

#[tokio::test]
async fn stopping_an_interrupted_run_cancels_every_branch() {
    let host = host();
    let (root, _, before) = interrupted_run(&host).await;
    let script = replies();
    let execution = host.execution(NAME, &script).await;
    let stopped = execution
        .stop(NAME, &root)
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(stopped.status.as_deref(), Some("cancelled"));
    assert_cancelled_family(&execution, &root);
    assert_eq!(children(&execution, &root)[0], before[0]);
    resume_answers_cancelled(&execution, &root).await;
    assert!(script.steps().is_empty(), "{:?}", script.steps());
    let repeated = execution.stop(NAME, &root).await;
    assert_eq!(
        repeated.err().map(|rejection| rejection.code).as_deref(),
        Some("SESSION_NOT_RUNNING")
    );
}

#[tokio::test]
async fn the_cli_cancels_an_interrupted_run_without_its_workflow() {
    let host = host();
    let (root, _, _) = interrupted_run(&host).await;
    let args = [
        "resume".to_owned(),
        root.to_string(),
        "--cancel-interrupted".to_owned(),
        "--session-store".to_owned(),
        host.root.join("sessions").display().to_string(),
    ];
    let invocation = crate::commands::parse(crate::cli::toplevel::TopLevel::Session, &args)
        .unwrap_or_else(|error| panic!("{}", error.0));
    let status = invocation
        .execute(&host.ctx, tokio_util::sync::CancellationToken::new())
        .await;
    assert_eq!(status, crate::cli::exit::ExitStatus::Success);
    let execution = host.execution(NAME, &replies()).await;
    assert_cancelled_family(&execution, &root);
}

const UNFENCED: &str = "SELECT COUNT(*) FROM workflow_session_claims WHERE phase!='released'";

/// The run is cancelled, nothing below it is running and no claim is live.
fn assert_cancelled_family(execution: &LocalExecution, root: &SessionId) {
    assert_eq!(load(execution, root).status, SessionStatus::Cancelled);
    assert_every_session_settled(execution);
    assert_eq!(count(execution, UNFENCED), 0);
}

async fn resume_answers_cancelled(execution: &LocalExecution, root: &SessionId) {
    let before = load(execution, root);
    let resumed = execution
        .resume(resume_input(NAME, root), LaunchControls::default())
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("cancelled"));
    assert!(!resumed.result.accepted, "{:?}", resumed.result.diagnostics);
    assert_eq!(load(execution, root), before);
}

#[tokio::test]
async fn cancelling_a_running_wave_cancels_the_run_and_every_branch() {
    let host = host();
    let marker = host.root.join(MARKER);
    let script = Arc::new(Script {
        replies: split(),
        hanging: Some(("item", marker.clone())),
        returns_before_hanging: 1,
        ..Default::default()
    });
    let execution = host.execution(NAME, &script).await;
    let cancel = tokio_util::sync::CancellationToken::new();
    let controls = LaunchControls {
        cancel: Some(cancel.clone()),
        ..Default::default()
    };
    let mut request = input();
    request.workflow_name = NAME.into();
    request.runtime_variables = WorkflowJsonObject::new(json!({"workflowInput":{}}));
    let run = tokio::time::timeout(Duration::from_secs(120), async {
        tokio::join!(execution.launch(request, controls), async {
            while !marker.is_file() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            cancel.cancel();
        })
    });
    let (launched, ()) = run.await.expect("a cancelled wave must end");
    let launched =
        launched.unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    let root = SessionId::new(launched.session_id).unwrap();
    assert_cancelled_family(&execution, &root);
    let branches = children(&execution, &root);
    let statuses: Vec<_> = branches.iter().map(|branch| branch.status).collect();
    assert_eq!(
        statuses,
        [
            SessionStatus::Completed,
            SessionStatus::Cancelled,
            SessionStatus::Cancelled
        ]
    );
    resume_answers_cancelled(&execution, &root).await;
    assert_eq!(script.steps(), ["split", "item", "item"]);
}

/// The wave is pinned and its branches admitted, but none has started.
#[tokio::test]
async fn a_cancelled_resume_of_a_pinned_wave_settles_every_branch() {
    let host = host();
    let crash = "BEFORE INSERT ON workflow_attempt_proofs WHEN NEW.session_id LIKE 'fanout-%'";
    let id = crash_run(&host, &replies(), NAME, crash, &["split"]).await;
    let script = replies();
    let execution = host.execution(NAME, &script).await;
    assert_eq!(children(&execution, &id)[0].status, SessionStatus::Running);
    let cancel = tokio_util::sync::CancellationToken::new();
    cancel.cancel();
    let controls = LaunchControls {
        cancel: Some(cancel),
        ..Default::default()
    };
    let resumed = execution
        .resume(resume_input(NAME, &id), controls)
        .await
        .unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("cancelled"));
    let branches = children(&execution, &id);
    assert_eq!(branches.len(), 3);
    for branch in &branches {
        assert_eq!(branch.status, SessionStatus::Cancelled, "{branch:?}");
    }
    assert_cancelled_family(&execution, &id);
    resume_answers_cancelled(&execution, &id).await;
    assert!(script.steps().is_empty(), "{:?}", script.steps());
}

/// A crash before the wave is pinned proves that no branch was dispatched.
#[tokio::test]
async fn resume_pins_a_wave_that_was_only_staged() {
    let host = host();
    let id = crash_run(
        &host,
        &replies(),
        NAME,
        "BEFORE INSERT ON workflow_local_fanout_waves",
        &["split"],
    )
    .await;
    let (_, steps) = resume_completes(&host, &id).await;
    assert_eq!(steps, ["item", "item", "item", "merge"]);
}

/// A resume cancelled before the wave publishes ends the source with the
/// session, whether or not the wave was pinned.
#[tokio::test]
async fn a_cancelled_resume_of_a_staged_fanout_ends_its_source() {
    for crash in [
        "BEFORE INSERT ON workflow_local_fanout_waves",
        "BEFORE INSERT ON workflow_attempt_proofs WHEN NEW.session_id LIKE 'fanout-%'",
    ] {
        let host = host();
        let id = crash_run(&host, &replies(), NAME, crash, &["split"]).await;
        let script = replies();
        let execution = host.execution(NAME, &script).await;
        let cancel = tokio_util::sync::CancellationToken::new();
        cancel.cancel();
        let controls = LaunchControls {
            cancel: Some(cancel),
            ..Default::default()
        };
        let resumed = execution
            .resume(resume_input(NAME, &id), controls)
            .await
            .unwrap_or_else(|rejection| panic!("{crash}: {}", rejection.code));
        assert_eq!(resumed.status.as_deref(), Some("cancelled"));
        let root = load(&execution, &id);
        assert_eq!(root.status, SessionStatus::Cancelled);
        assert_eq!(root.executions[0].status, ExecutionStatus::Cancelled);
        assert!(root.recovery_lineage.is_some());
        assert!(script.steps().is_empty(), "{:?}", script.steps());
        for branch in children(&execution, &id) {
            assert_eq!(branch.status, SessionStatus::Cancelled, "{branch:?}");
        }
        assert_cancelled_family(&execution, &id);
    }
}
