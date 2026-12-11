use super::*;

#[test]
fn durable_loop_config_checks_both_markers_and_trusted_default() {
    let config = json!({"version": 1, "input": 2, "trusted": 3});
    let metadata = json!({"_nokoLoopOverrideVersion": config});
    let witness = json!({"loopOverride": config, "maxLoopIterations": 2});
    let admission = loop_admission(Some(2), 3, Some(5));
    let check = |metadata: &_, witness: &_, trusted, steps, admission| {
        recover_loop_iterations(metadata, witness, trusted, steps, admission)
    };
    assert_eq!(
        check(&metadata, &witness, 3, Some(5), Some(&admission))
            .unwrap()
            .0,
        2
    );
    assert!(check(&json!({}), &witness, 3, Some(5), Some(&admission)).is_err());
    assert!(check(&metadata, &json!({}), 3, Some(5), Some(&admission)).is_err());
    assert!(check(&metadata, &witness, 4, Some(5), Some(&admission)).is_err());
    assert!(check(&metadata, &witness, 3, Some(6), Some(&admission)).is_err());
    assert!(check(&metadata, &witness, 3, Some(5), None).is_err());
    assert_eq!(check(&json!({}), &json!({}), 0, None, None).unwrap().0, 0);
    assert!(check(&json!({}), &json!({}), 3, Some(5), Some(&admission)).is_err());
    let edited = json!({"version": 1, "input": 1, "trusted": 3});
    let metadata = json!({"_nokoLoopOverrideVersion": edited});
    let witness = json!({"loopOverride": edited, "maxLoopIterations": 1});
    assert!(check(&metadata, &witness, 3, Some(5), Some(&admission)).is_err());
}
#[test]
fn durable_timeout_admission_rejects_coordinated_metadata_changes() {
    let admission = timeout_admission(None, 3, Some(5), Some(45));
    let metadata = json!({"_nokoDefaultTimeoutVersion": 1});
    let witness = json!({"defaultTimeoutMs": 45});
    assert_eq!(
        recover_default_timeout(&metadata, &witness, Some(&admission)).unwrap(),
        Some(45)
    );
    assert!(recover_default_timeout(&json!({}), &json!({}), Some(&admission)).is_err());
    assert!(
        recover_default_timeout(
            &metadata,
            &json!({"defaultTimeoutMs": 46}),
            Some(&admission)
        )
        .is_err()
    );
    assert_eq!(
        recover_default_timeout(
            &json!({}),
            &json!({}),
            Some(&loop_admission(None, 3, Some(5)))
        )
        .unwrap(),
        None
    );
    assert_eq!(
        recover_default_timeout(&json!({}), &json!({}), None).unwrap(),
        None
    );
    let empty = timeout_admission(None, 3, Some(5), None);
    assert_eq!(
        recover_default_timeout(&metadata, &json!({"defaultTimeoutMs": null}), Some(&empty))
            .unwrap(),
        None
    );
    for invalid in [json!(0), json!(2147483648_i64), json!(-1), json!("45")] {
        let mut altered = admission.clone();
        altered["defaultTimeoutMs"] = invalid.clone();
        assert!(
            recover_default_timeout(
                &metadata,
                &json!({"defaultTimeoutMs": invalid}),
                Some(&altered)
            )
            .is_err()
        );
    }
}
