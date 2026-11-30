use noko_registry::routine::set_overlap_policy;
use noko_routine::OverlapSettings;
use serde_json::json;

#[test]
fn routine_overlap_preserves_manual_binding_fields() {
    let mut binding = json!({"enabled": true, "manual": {"note": "keep"}, "maxConcurrentRuns": 9});
    let settings = OverlapSettings {
        policy: Some("queue".into()),
        max_queued_runs: Some(3),
        max_concurrent_runs: None,
    };
    assert!(set_overlap_policy(&mut binding, &settings).is_ok());
    assert_eq!(
        binding,
        json!({"enabled": true, "manual": {"note": "keep"}, "overlapPolicy": "queue", "maxQueuedRuns": 3})
    );
}

#[test]
fn routine_overlap_rejects_invalid_without_mutation() {
    let mut binding = json!({"enabled": true, "overlapPolicy": "skip"});
    let original = binding.clone();
    let settings = OverlapSettings {
        policy: Some("queue".into()),
        max_queued_runs: Some(0),
        max_concurrent_runs: None,
    };
    assert!(set_overlap_policy(&mut binding, &settings).is_err());
    assert_eq!(binding, original);
    let mut non_object = json!([1, 2]);
    let original = non_object.clone();
    assert!(set_overlap_policy(&mut non_object, &OverlapSettings::default()).is_err());
    assert_eq!(non_object, original);
}
