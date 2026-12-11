//! Calls made inside fanout branches, and the branch capture context the callee
//! inherits.
use super::*;

fn tracked_items() -> Script {
    Script {
        replies: [(
            "split",
            json!({"items": [{"paths": ["a"]}, {"paths": ["b"]}]}),
        )]
        .into(),
        ..Default::default()
    }
}

/// The `(branch, step)` labels of every capture in the delivered evidence.
fn captures(join: &Value) -> Vec<(String, String)> {
    let evidence = &join["fanoutJoin"]["changeEvidence"];
    assert_eq!(evidence["complete"], true, "{evidence}");
    evidence["artifactPaths"]
        .as_array()
        .unwrap()
        .iter()
        .map(|path| {
            let record: Value =
                serde_json::from_slice(&std::fs::read(path.as_str().unwrap()).unwrap()).unwrap();
            let field = |name: &str| record[name].as_str().unwrap().to_owned();
            (field("branchId"), field("stepId"))
        })
        .collect()
}

/// The host owns the workspace that holds the capture records.
async fn run(name: &str) -> (Host, Vec<String>, SessionSnapshot) {
    let host = Host::new();
    let script = Arc::new(tracked_items());
    let execution = host.execution(name, &script).await;
    let id = SessionId::new(launch(&execution, name).await.unwrap()).unwrap();
    let root = load(&execution, &id);
    assert_eq!(
        root.status,
        SessionStatus::Completed,
        "{:?}",
        root.executions
    );
    (host, script.steps(), root)
}

fn assert_callee_captured(root: &SessionSnapshot, steps: &[&str]) {
    let captured = captures(&delivery(root, "merge"));
    for branch in ["0", "1"] {
        for step in steps {
            for label in [format!("before:{step}"), format!("after:{step}")] {
                assert!(
                    captured.contains(&(branch.to_owned(), label.clone())),
                    "{branch} {label}: {captured:?}"
                );
            }
        }
    }
}

#[tokio::test]
async fn a_concurrent_local_branch_call_inherits_the_capture_context() {
    let (_host, steps, root) = run("xwf-branch-tracked").await;
    assert_eq!(steps.iter().filter(|step| *step == "finish").count(), 2);
    assert_callee_captured(&root, &["item", "work", "finish"]);
}

#[tokio::test]
async fn an_external_fanout_callee_calls_a_workflow() {
    let (_host, steps, root) = run("xwf-ext-fan-call").await;
    for step in ["item", "work", "finish", "wrap"] {
        assert_eq!(
            steps.iter().filter(|name| *name == step).count(),
            2,
            "{step}: {steps:?}"
        );
    }
    assert_callee_captured(&root, &["item", "work", "finish", "wrap"]);
}

#[tokio::test]
async fn a_read_only_external_fanout_still_refuses_a_calling_callee() {
    let host = Host::new();
    let script = Arc::new(tracked_items());
    let name = "xwf-ext-fan-call-readonly";
    let execution = host.execution(name, &script).await;
    let error = launch(&execution, name).await.unwrap_err();
    assert!(
        error.message.contains("lacks a read-only proof"),
        "{}",
        error.message
    );
    assert!(script.steps().is_empty(), "{:?}", script.steps());
}
