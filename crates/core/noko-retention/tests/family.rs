use noko_retention::family::{
    ByteKind, FamilyPolicy, ProtectionReason, Scope, SessionMetadata, SessionStatus, plan_families,
};
use std::collections::BTreeSet;

fn session(id: &str, root: &str, parent: Option<&str>, time: i64) -> SessionMetadata {
    SessionMetadata {
        session_id: id.into(),
        workflow_id: "w".into(),
        root_id: root.into(),
        parent_id: parent.map(str::to_owned),
        statuses: vec![SessionStatus::Completed],
        updated_at: Some(time),
        result_bytes: 5,
        message_bytes: 1,
        active_lease: false,
        active_task: false,
        pending_handover: false,
        pins: vec![],
    }
}
fn policy() -> FamilyPolicy {
    FamilyPolicy {
        max_age_seconds: None,
        max_bytes: Some(10),
        family_limit: 2,
        scope: Scope::AllExcept(BTreeSet::new()),
        byte_kind: ByteKind::Results,
    }
}

#[test]
fn families_are_indivisible_and_ordered() {
    let mut live = session("later", "later", None, 20);
    live.active_lease = true;
    let plan = plan_families(
        vec![
            live,
            session("child", "root", Some("root"), 2),
            session("root", "root", None, 1),
        ],
        &policy(),
        100,
    )
    .unwrap();
    assert_eq!(plan.before_bytes, 15);
    assert_eq!(plan.selected.len(), 1);
    assert_eq!(plan.selected[0].members.len(), 2);
    assert_eq!(plan.remaining_bytes, 5);
    assert_eq!(
        plan.protected[0].protection,
        Some(ProtectionReason::ActiveLease)
    );
}
#[test]
fn invalid_metadata_fails_closed() {
    let s = session("s", "s", None, 1);
    assert!(plan_families(vec![s.clone(), s], &policy(), 100).is_err());
    let missing = plan_families(
        vec![session("child", "missing", Some("missing"), 1)],
        &policy(),
        100,
    )
    .unwrap();
    assert_eq!(
        missing.protected[0].protection,
        Some(ProtectionReason::UnresolvedLineage)
    );
    let mut a = session("a", "a", None, 1);
    a.result_bytes = u64::MAX;
    assert!(plan_families(vec![a, session("b", "b", None, 2)], &policy(), 100).is_err());
}

#[test]
fn cyclic_parent_chain_is_protected() {
    let items = vec![
        session("root", "root", None, 1),
        session("a", "root", Some("b"), 1),
        session("b", "root", Some("a"), 1),
    ];
    let plan = plan_families(items, &policy(), 100).unwrap();
    assert_eq!(
        plan.protected[0].protection,
        Some(ProtectionReason::UnresolvedLineage)
    );
    assert!(plan.selected.is_empty());
}
