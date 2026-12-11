use noko_mesh::{
    db,
    delegate_sub::SubTaskStore,
    rpc::{AnswerResult, CancelResult, DelegateAck, RejectReason},
};
use serde_json::json;

#[test]
fn lean_md_vectors_answer_cancel_admission() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("mesh.sqlite");
    let mut store = SubTaskStore::new(db::open(&path, &noko_clock::SystemClock).unwrap()).unwrap();
    // vector_md_25 and vector_md_26: acceptance, capacity, duplicate and replay.
    assert_eq!(store.admit("3", 2, 1).unwrap(), DelegateAck::Accepted);
    assert_eq!(
        store.admit("4", 2, 1).unwrap(),
        DelegateAck::Rejected(RejectReason::Overloaded)
    );
    assert_eq!(
        store.admit("3", 2, 1).unwrap(),
        DelegateAck::DuplicateInFlight
    );
    assert!(store.record_request("3", 2, "3").unwrap());
    assert!(store.record_request("3", 2, "4").unwrap());
    // vector_md_18 through vector_md_20.
    assert_eq!(
        store.answer("3", 2, "3", &json!(8)).unwrap(),
        AnswerResult::Resolved
    );
    assert_eq!(
        store.answer("3", 2, "4", &json!(5)).unwrap(),
        AnswerResult::Resolved
    );
    assert_eq!(
        store.answer("3", 2, "4", &json!(5)).unwrap(),
        AnswerResult::AlreadyResolved
    );
    assert_eq!(
        store.answer("3", 2, "4", &json!(6)).unwrap(),
        AnswerResult::Conflict
    );
    assert_eq!(
        store.answer("3", 2, "9", &json!(5)).unwrap(),
        AnswerResult::NotPending
    );
    assert_eq!(
        store.answer("3", 1, "3", &json!(5)).unwrap(),
        AnswerResult::StaleAttempt
    );
    // vector_md_21 and vector_md_24.
    assert_eq!(
        store.cancel("3", 2, false, 1).unwrap(),
        CancelResult::CancelAck { stopped_at_ms: 1 }
    );
    assert_eq!(
        store.cancel("3", 2, false, 1).unwrap(),
        CancelResult::AlreadyTerminal
    );
    assert_eq!(
        store.admit("3", 2, 1).unwrap(),
        DelegateAck::ReplayTerminal {
            status: "Cancelled".into()
        }
    );
    // vector_md_22 and vector_md_23.
    assert_eq!(store.admit("4", 3, 1).unwrap(), DelegateAck::Accepted);
    assert!(store.start("4", 3).unwrap());
    assert_eq!(
        store.cancel("4", 3, true, 2).unwrap(),
        CancelResult::CancelPending
    );
    assert_eq!(
        store.cancel("4", 3, false, 2).unwrap(),
        CancelResult::CancelPending
    );
    assert_eq!(
        store.cancel("4", 3, true, 2).unwrap(),
        CancelResult::CancelAck { stopped_at_ms: 2 }
    );
}

#[test]
fn lean_vector_names_exist_sub() {
    let lean = include_str!("../../../../formal/NokoSpec/Protocol/MeshDelegation.lean");
    for number in 18..=26 {
        assert!(lean.contains(&format!("theorem vector_md_{number} ")));
    }
    for name in ["applyDroneAnswer", "applySubCancel", "admitDelegate"] {
        assert!(lean.contains(&format!("def {name} ")));
    }
}
