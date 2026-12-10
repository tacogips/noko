use noko_session::{ExecutionStatus, riela_execution::from_expanded_riela};
use serde_json::Value;

#[test]
fn captured_riela_execution_statuses_map_to_session_executions() {
    let captures: [(&str, &[ExecutionStatus]); 3] = [
        (
            include_str!("../../../../testdata/golden/interop/a-session/gen13.json"),
            &[ExecutionStatus::Completed, ExecutionStatus::Completed],
        ),
        (
            include_str!("../../../../testdata/golden/interop/b-resume/suspended.json"),
            &[ExecutionStatus::Completed],
        ),
        (
            include_str!("../../../../testdata/golden/interop/b-resume/killed.json"),
            &[ExecutionStatus::Running],
        ),
    ];
    for (capture, expected_statuses) in captures {
        let value: Value = serde_json::from_str(capture).unwrap();
        let executions = value["status"]["executions"].as_array().unwrap();
        assert_eq!(executions.len(), expected_statuses.len());
        for (execution, expected_status) in executions.iter().zip(expected_statuses) {
            let mapped = from_expanded_riela(execution).unwrap();
            assert_eq!(mapped.execution_id.as_str(), execution["executionId"]);
            assert_eq!(mapped.input_snapshot, execution["inputSnapshot"]);
            assert_eq!(
                mapped.accepted_output.as_ref(),
                execution
                    .get("acceptedOutput")
                    .and_then(|v| v.get("payload"))
            );
            assert_eq!(&mapped.status, expected_status);
            assert_eq!(
                serde_json::to_value(mapped.started_at).unwrap(),
                execution["createdAt"]
            );
            let expected_completed = match expected_status {
                ExecutionStatus::Running => Value::Null,
                _ => execution["updatedAt"].clone(),
            };
            assert_eq!(
                serde_json::to_value(mapped.completed_at).unwrap(),
                expected_completed
            );
        }
    }
}

#[test]
fn unknown_riela_execution_status_is_rejected() {
    let capture: Value = serde_json::from_str(include_str!(
        "../../../../testdata/golden/interop/a-session/gen13.json"
    ))
    .unwrap();
    let mut value = capture["status"]["executions"][0].clone();
    value["status"] = "future-status".into();
    assert!(from_expanded_riela(&value).is_err());
}

#[test]
fn riela_payload_references_expand_and_reject_cycles_and_missing_entries() {
    use noko_session::riela_execution::expand_payload_refs;
    use serde_json::json;
    let entries = std::collections::HashMap::from([
        ("first", json!({"next": {"$rielaPayloadRef": "second"}})),
        ("second", json!({"value": 42})),
        ("loop", json!({"$rielaPayloadRef": "loop"})),
    ]);
    let lookup = |key: &str| entries.get(key).cloned();
    assert_eq!(
        expand_payload_refs(&json!({"$rielaPayloadRef": "first"}), &lookup).unwrap(),
        json!({"next": {"value": 42}})
    );
    assert!(expand_payload_refs(&json!({"$rielaPayloadRef": "loop"}), &lookup).is_err());
    assert!(expand_payload_refs(&json!({"$rielaPayloadRef": "missing"}), &lookup).is_err());
    assert!(
        expand_payload_refs(&json!({"$rielaPayloadRef": "first", "other": 1}), &lookup).is_err()
    );
}
