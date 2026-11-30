use noko_workflow::review_finding::{FindingSource, extract_findings, replay_variables};
use serde_json::json;

#[test]
fn extraction_and_replay_match_upstream() {
    let payload = json!({"issue":"I", "mode":"issue-resolution", "findings":[
        {"severity":"UNKNOWN", "message":"skip"},
        {"severity":" Critical ","requiredChange":"repair", "file":"a.rs", "line":-3, "targetStep":"target"},
        {"severity":"medium", "message":"global"},
        {"severity":"low", "message":"minor"},
        {"severity":"high", "message":"other", "targetStepId":"else"},
        {"severity":"high", "message":" "}
    ]});
    let findings = extract_findings(&FindingSource {
        session_id: "s",
        step_id: "review",
        execution_id: "e",
        attempt: 2,
        accepted_at: "date",
        payload: &payload,
    });
    assert_eq!(findings.len(), 4);
    assert_eq!(findings[0].id, "s-review-attempt-2-finding-2");
    let variables = replay_variables(&findings, "target");
    assert_eq!(
        variables["priorReviewFeedback"],
        "- [high] a.rs:-3 repair Feedback: repair\n- [mid] global"
    );
    assert_eq!(
        variables["priorReviewFindings"],
        json!([
            {"id":"s-review-attempt-2-finding-2","severity":"high","sourceReviewStepId":"review","sourceStepExecutionId":"e","message":"repair","issueReference":"I","workflowMode":"issue-resolution","targetStepId":"target","filePath":"a.rs","line":-3.0,"feedback":"repair"},
            {"id":"s-review-attempt-2-finding-3","severity":"mid","sourceReviewStepId":"review","sourceStepExecutionId":"e","message":"global","issueReference":"I","workflowMode":"issue-resolution"}
        ])
    );
    let mut excluded = findings.clone();
    for finding in &mut excluded {
        finding.status = "addressed".into();
    }
    assert!(replay_variables(&excluded, "target").is_empty());
}
