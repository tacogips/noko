use noko_specialist::router::{
    DecisionKind, Route, RoutingOutcome, SpecialistDecision, settle, truncate_reason,
};

fn decision(id: &str, kind: DecisionKind) -> SpecialistDecision {
    SpecialistDecision {
        specialist_id: id.into(),
        kind,
        reason: String::new(),
    }
}

#[test]
fn status_precedence_and_eligibility() {
    let eligible = vec!["a".into(), "b".into()];
    let mut decisions = vec![
        decision("a", DecisionKind::Status),
        decision("b", DecisionKind::Clarify),
    ];
    assert_eq!(
        settle(Route::Work, &decisions, &eligible, &[]),
        RoutingOutcome::Status
    );
    decisions.push(decision("b", DecisionKind::Claim));
    assert_eq!(
        settle(Route::Work, &decisions, &eligible, &[]),
        RoutingOutcome::RoutingClarification
    );
    assert_eq!(
        settle(Route::Work, &decisions, &["b".into()], &[]),
        RoutingOutcome::NewWork("b".into())
    );
    assert_eq!(settle(Route::Status, &[], &[], &[]), RoutingOutcome::Status);
    assert_eq!(settle(Route::Cancel, &[], &[], &[]), RoutingOutcome::Status);
}

#[test]
fn claimant_selection_is_order_independent() {
    let mut decisions = vec![
        decision("z", DecisionKind::Claim),
        decision("a", DecisionKind::Claim),
        decision("z", DecisionKind::Claim),
    ];
    let eligible = vec!["a".into(), "z".into()];
    assert_eq!(
        settle(Route::Work, &decisions, &eligible, &[]),
        RoutingOutcome::NewWork("a".into())
    );
    decisions.reverse();
    assert_eq!(
        settle(Route::Work, &decisions, &eligible, &[]),
        RoutingOutcome::NewWork("a".into())
    );
    assert_eq!(
        settle(Route::Work, &decisions, &eligible, &["z".into()]),
        RoutingOutcome::NewWork("z".into())
    );
}

#[test]
fn reason_truncates_unicode_scalars() {
    let input = "界🙂".repeat(300);
    let result = truncate_reason(&input);
    assert_eq!(result.chars().count(), 512);
    assert_eq!(result, "界🙂".repeat(256));
}

proptest::proptest! {
    #[test]
    fn reversing_arbitrary_decisions_preserves_result(kinds in proptest::collection::vec((0u8..4, 0u8..4), 0..80)) {
        let decisions: Vec<_> = kinds.into_iter().map(|(id, kind)| decision(
            &format!("specialist-{id}"),
            match kind { 0 => DecisionKind::Status, 1 => DecisionKind::Claim, 2 => DecisionKind::Clarify, _ => DecisionKind::Decline },
        )).collect();
        let eligible = vec!["specialist-0".into(), "specialist-1".into(), "specialist-2".into()];
        let priority = vec!["specialist-2".into(), "specialist-0".into()];
        let expected = settle(Route::Work, &decisions, &eligible, &priority);
        let mut reversed = decisions;
        reversed.reverse();
        proptest::prop_assert_eq!(expected, settle(Route::Work, &reversed, &eligible, &priority));
    }
}

#[test]
fn utc_timestamp_is_whole_seconds() {
    use chrono::{TimeZone, Utc};
    let time = Utc.timestamp_opt(1, 999_999_999).unwrap();
    assert_eq!(
        noko_specialist::router::format_utc_seconds(time),
        "1970-01-01T00:00:01Z"
    );
}
