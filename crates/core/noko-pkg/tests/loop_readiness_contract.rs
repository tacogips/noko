use noko_pkg::loop_readiness::{
    LOOP_NOTIFICATION_PORTABILITY, LOOP_READINESS, WorkflowLoop, decode_workflow_loop,
    evaluate_loop_readiness, loop_notification_warnings, loop_readiness_issues,
};
use serde_json::{Value, json};

fn decode(value: Value) -> Option<WorkflowLoop> {
    decode_workflow_loop(&serde_json::to_vec(&value).unwrap()).unwrap()
}

#[test]
fn readiness_gates_required_loops_and_keeps_ordered_advice_for_optional_loops() {
    let absent = decode(json!({"id": "fixture", "nodes": []}));
    assert!(absent.is_none());
    assert!(loop_readiness_issues(absent.as_ref()).is_empty());
    let optional = decode(json!({"loop":{"required":false}})).unwrap();
    assert!(loop_readiness_issues(Some(&optional)).is_empty());

    let required = decode(json!({"loop":{"required":true}})).unwrap();
    let issues = loop_readiness_issues(Some(&required));
    assert_eq!(issues, evaluate_loop_readiness(&optional));
    assert!(issues.iter().all(|issue| issue.code == LOOP_READINESS));
    assert_eq!(
        issues
            .iter()
            .map(|issue| issue.path.as_str())
            .collect::<Vec<_>>(),
        [
            "workflow.loop.evidence.required",
            "workflow.loop.evidence.artifactRootPolicy",
            "workflow.loop.gates",
            "workflow.loop.implementationPlan.required",
            "workflow.loop.implementationPlan.pathPattern",
            "workflow.loop.policies.mutation",
            "workflow.loop.policies.process",
        ]
    );
}

#[test]
fn readiness_reports_nested_policy_omissions_and_accepts_a_complete_contract() {
    let mut value = json!({"loop":{
        "required":true,
        "evidence":{"required":true,"artifactRootPolicy":"runtime-owned"},
        "gates":[{"id":"review"}],
        "implementationPlan":{"required":true,"pathPattern":"plans/*.md"},
        "policies":{"mutation":{"scratchRoot":""},"process":{}}
    }});
    let incomplete = decode(value.clone()).unwrap();
    let issues = loop_readiness_issues(Some(&incomplete));
    assert_eq!(
        issues
            .iter()
            .map(|issue| issue.path.as_str())
            .collect::<Vec<_>>(),
        [
            "workflow.loop.policies.mutation.allowedWriteRoots",
            "workflow.loop.policies.mutation.scratchRoot",
            "workflow.loop.policies.mutation.commit",
            "workflow.loop.policies.mutation.push",
            "workflow.loop.policies.process.nestedNoko",
            "workflow.loop.policies.process.nestedCodex",
            "workflow.loop.policies.process.allowedBackends",
        ]
    );
    value["loop"]["policies"] = json!({
        "mutation":{"allowedWriteRoots":["."],"scratchRoot":"scratch","commit":"deny","push":"deny"},
        "process":{"nestedNoko":"deny","nestedCodex":"deny","allowedBackends":["codex"]}
    });
    let valid = decode(value.clone()).unwrap();
    assert!(loop_readiness_issues(Some(&valid)).is_empty());
    value["loop"]["policies"]["process"] =
        json!({"nestedRiela":"deny","nestedCodex":"deny","allowedBackends":["codex"]});
    let retired = decode(value).unwrap();
    assert_eq!(
        loop_readiness_issues(Some(&retired))
            .iter()
            .map(|issue| issue.path.as_str())
            .collect::<Vec<_>>(),
        ["workflow.loop.policies.process.nestedNoko"]
    );
    assert!(decode_workflow_loop(br#"{"loop":{"required":"yes"}}"#).is_err());
}

#[test]
fn command_notification_warnings_are_advisory_and_keep_authored_order() {
    let authored = decode(json!({
        "id":"fixture", "loop":{"notifications":{"channels":[
            {"type":"webhook","urlEnv":"HOOK_URL"},
            {"type":"command","argv":["local-notifier"]},
            {"type":"unknown"},
            {"type":"command","argv":["another-notifier"]}
        ]}}
    }))
    .unwrap();
    assert!(loop_readiness_issues(Some(&authored)).is_empty());
    assert!(loop_notification_warnings(None).is_empty());
    let warnings = loop_notification_warnings(Some(&authored));
    assert_eq!(
        warnings
            .iter()
            .map(|warning| (warning.code, warning.path.as_str()))
            .collect::<Vec<_>>(),
        [
            (
                LOOP_NOTIFICATION_PORTABILITY,
                "workflow.loop.notifications.channels[1]"
            ),
            (
                LOOP_NOTIFICATION_PORTABILITY,
                "workflow.loop.notifications.channels[3]"
            ),
        ]
    );
}
