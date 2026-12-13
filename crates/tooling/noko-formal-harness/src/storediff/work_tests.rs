use super::*;
use noko_sqlitex::turso::params;
use std::collections::BTreeSet;

#[test]
fn initialized_work_schema_matches_projection_inventory() {
    let store = WorkStore::new().unwrap();
    store
        .store
        .transaction(|tx| {
            let conn = tx.connection();
            let mut stmt = conn
                .prepare("SELECT name FROM sqlite_master WHERE type='table' AND name GLOB 'work_*'")
                .unwrap();
            let actual: BTreeSet<String> = stmt
                .query_map([], |row| row.get(0))
                .unwrap()
                .collect::<Result<_, _>>()
                .unwrap();
            let expected: BTreeSet<String> = DROPPED_TABLES
                .iter()
                .copied()
                .chain(RETAINED_COLUMNS.iter().map(|(name, _)| *name))
                .map(str::to_owned)
                .collect();
            assert_eq!(actual, expected);
            for (table, retained) in RETAINED_COLUMNS {
                let dropped = DROPPED_COLUMNS
                    .iter()
                    .find(|(name, _)| name == table)
                    .unwrap()
                    .1;
                let mut stmt = conn
                    .prepare(&format!("PRAGMA table_info({table})"))
                    .unwrap();
                let actual: BTreeSet<String> = stmt
                    .query_map([], |row| row.get(1))
                    .unwrap()
                    .collect::<Result<_, _>>()
                    .unwrap();
                let expected: BTreeSet<String> = retained
                    .iter()
                    .chain(dropped)
                    .map(|s| (*s).to_owned())
                    .collect();
                assert_eq!(actual, expected, "columns in {table}");
            }
            Ok(())
        })
        .unwrap();
}

#[test]
fn nonnumeric_ids_and_foreign_keys_are_canonical() {
    let mut state = json!({"tasks":[["task-ulid", {}]], "attempts":[["attempt-ulid", {"taskId":"task-ulid"}]], "leases":[["attempt-ulid", {}]], "cancellations":[], "appliedDecisions":[["decision-ulid", {"taskId":"task-ulid","attemptId":"attempt-ulid","handoverId":"handover-ulid"}]], "handovers":[["handover-ulid", {"successor":"attempt-ulid","decisionId":"decision-ulid"}]]});
    IdMaps::default().project(&mut state);
    assert_eq!(state["attempts"][0][1]["taskId"], state["tasks"][0][0]);
    assert_eq!(state["attempts"][0][0], state["leases"][0][0]);
    assert_eq!(
        state["appliedDecisions"][0][1]["attemptId"],
        state["attempts"][0][0]
    );
    assert_eq!(
        state["appliedDecisions"][0][1]["handoverId"],
        state["handovers"][0][0]
    );
    assert_eq!(
        state["handovers"][0][1]["decisionId"],
        state["appliedDecisions"][0][0]
    );
    assert_eq!(
        state["handovers"][0][1]["successor"],
        state["attempts"][0][0]
    );
    project_state(&state).validate().unwrap();
}

#[test]
fn operator_move_handover_is_projected() {
    use crate::storediff::StoreAdapter;
    let store = WorkStore::new().unwrap();
    store.store.immediate_transaction(|tx| {
            tx.connection().execute(
                "INSERT INTO work_handovers(id,task_id,session_id,payload_json,digest,status) VALUES('3','1','2',?1,'digest','sealed')",
                params![r#"{"reason":{"kind":"operatorMove"}}"#],
            ).unwrap();
            Ok(())
        }).unwrap();
    let snapshot = store.snapshot().unwrap();
    let handovers = &snapshot.tables["handovers"];
    assert_eq!(handovers.len(), 1);
    assert_eq!(handovers[0]["status"], CanonValue::Text("sealed".into()));
    assert_eq!(
        handovers[0]["questionsAnswered"],
        CanonValue::Int("1".into())
    );
    assert_eq!(handovers[0]["checkpointOk"], CanonValue::Int("1".into()));
}

#[test]
fn human_reject_fixture_persists_and_projects_application() {
    use crate::storediff::StoreAdapter;
    let mut store = WorkStore::new().unwrap();
    store.store.immediate_transaction(|tx| {
            tx.connection().execute_batch(
                "DELETE FROM work_leases;                 UPDATE work_tasks SET state='needsDecision',version=3,fence=2,                   payload_json=json_set(payload_json,'$.state','needsDecision','$.version',3,'$.fence',2);                 UPDATE work_attempts SET state='reconciled',launch_phase='terminal',superseded_by_fence=2,                   payload_json=json_set(payload_json,'$.state','reconciled','$.launch.phase','terminal','$.supersededByFence',2);"
            ).unwrap();
            Ok(())
        }).unwrap();
    let decision = json!({"taskId":"1","kind":{"kind":"reject","fields":{}},"producer":{"kind":"human","fields":{}},"payload":"0","createdAt":"0","result":{"kind":"failed","fields":{}}});
    store.apply(&Op::ApplyDecision { id: 3, decision }).unwrap();
    let snapshot = store.snapshot().unwrap();
    assert_eq!(snapshot.tables["appliedDecisions"].len(), 1);
    assert_eq!(
        snapshot.tables["appliedDecisions"][0]["kind"],
        CanonValue::Text("reject".into())
    );
    assert_eq!(
        snapshot.tables["tasks"][0]["state"],
        CanonValue::Text("failed".into())
    );
}

#[test]
fn reserve_attempt_fixture_succeeds() {
    use crate::storediff::StoreAdapter;
    let mut store = WorkStore::new().unwrap();
    store.store.immediate_transaction(|tx| {
            tx.connection().execute_batch(r#"DELETE FROM work_leases; DELETE FROM work_attempts; UPDATE work_tasks SET state='ready',fence=0,payload_json=json_set(payload_json,'$.state','ready','$.fence',0,'$.plan',json('{"kind":"workflow","workflow":{"name":"workflow"}}'));"#).unwrap();
            Ok(())
        }).unwrap();
    store
        .apply(&Op::ReserveAttempt {
            task_id: 1,
            attempt_id: 3,
        })
        .unwrap();
    assert_eq!(store.snapshot().unwrap().tables["attempts"].len(), 1);
}

#[test]
fn work_errors_have_explicit_classes() {
    use noko_work::error::WorkStoreError as E;
    use noko_work::workstore::TransitionError as T;
    let cases = [
        (E::Backend(String::new()), "unmodeled"),
        (
            E::IncompatibleSchemaGeneration {
                found: 1,
                expected: 2,
                path: Default::default(),
            },
            "unmodeled",
        ),
        (E::StaleInactivityObservation, "conflict"),
        (E::CancellationPending, "cancelled"),
        (E::LaunchTokenInvalid, "invalid"),
        (E::VersionConflict, "conflict"),
        (E::LiveAttemptExists, "conflict"),
        (E::UnansweredQuestions, "conflict"),
        (E::CheckpointFailed, "conflict"),
        (E::HandoverDigestMismatch, "conflict"),
        (E::InvalidAnswerSchema(String::new()), "invalid"),
        (E::UnsupportedAnswerSchemaKeyword(String::new()), "invalid"),
        (E::AnswerMustBeObject, "invalid"),
        (E::AnswerSchemaRejected(String::new()), "invalid"),
    ];
    for (error, expected) in cases {
        assert_eq!(work_error_class(&error), expected);
    }
    for (error, expected) in [
        (T::NotFound, "missing"),
        (T::InvalidInput, "invalid"),
        (T::Conflict, "conflict"),
        (T::Unauthorized, "unmodeled"),
        (T::Store(E::CancellationPending), "cancelled"),
    ] {
        assert_eq!(transition_error_class(&error), expected);
    }
}

#[test]
fn nonnumeric_task_round_trips_through_fence_operation() {
    use crate::storediff::StoreAdapter;
    let mut store = WorkStore::new().unwrap();
    store.store.immediate_transaction(|tx| {
        tx.connection().execute_batch(
            // Turso enforces foreign keys immediately (no `defer_foreign_keys`),
            // so re-key the task by insert, re-point, then delete.
            "INSERT INTO work_tasks(id,intent_id,version,fence,state,payload_json) SELECT 'task-alpha',intent_id,version,fence,state,json_set(payload_json,'$.id','task-alpha') FROM work_tasks WHERE id='1';\
             UPDATE work_attempts SET task_id='task-alpha',attempt_id='attempt-alpha',payload_json=json_set(payload_json,'$.taskId','task-alpha','$.id','attempt-alpha') WHERE task_id='1';\
             UPDATE work_evidence SET task_id='task-alpha' WHERE task_id='1';\
             DELETE FROM work_tasks WHERE id='1';"
        ).unwrap();
        Ok(())
    }).unwrap();
    let before = store.snapshot().unwrap();
    let CanonValue::Int(task_id) = &before.tables["tasks"][0]["id"] else {
        panic!("task id is not canonical")
    };
    let task_id: u64 = task_id.parse().unwrap();
    let CanonValue::Int(attempt_id) = &before.tables["attempts"][0]["id"] else {
        panic!("attempt id is not canonical")
    };
    let attempt_id: u64 = attempt_id.parse().unwrap();
    store
        .apply(&Op::FenceOrphan {
            task_id,
            attempt_id,
        })
        .unwrap();
    let after = store.snapshot().unwrap();
    assert_eq!(
        after.tables["tasks"][0]["id"],
        before.tables["tasks"][0]["id"]
    );
    assert_ne!(
        after.tables["tasks"][0]["fence"],
        before.tables["tasks"][0]["fence"]
    );
    assert_eq!(
        after.tables["attempts"][0]["taskId"],
        after.tables["tasks"][0]["id"]
    );
}

#[test]
fn seal_then_takeover_succeeds_with_authorized_fixture() {
    use crate::storediff::StoreAdapter;
    let mut store = WorkStore::new().unwrap();
    store.store.immediate_transaction(|tx| {
        tx.connection().execute(
            "UPDATE work_tasks SET payload_json=json_set(payload_json,'$.plan',json(?1)) WHERE id='1'",
            params![r#"{"kind":"workflow","workflow":{"name":"workflow"}}"#],
        ).unwrap();
        Ok(())
    }).unwrap();
    store.apply(&Op::AuthorizeLaunch { id: 2 }).unwrap();
    store
        .apply(&Op::SealHandover {
            task_id: 1,
            attempt_id: 2,
            handover_id: 3,
        })
        .unwrap();
    let sealed = store.snapshot().unwrap();
    assert_eq!(
        sealed.tables["handovers"][0]["status"],
        CanonValue::Text("sealed".into())
    );
    store
        .apply(&Op::GrantTakeover {
            id: 3,
            successor: 4,
        })
        .unwrap();
    let transferred = store.snapshot().unwrap();
    assert_eq!(
        transferred.tables["handovers"][0]["status"],
        CanonValue::Text("consumed".into())
    );
    assert_eq!(
        transferred.tables["handovers"][0]["successor"],
        CanonValue::Int("4".into())
    );
}

#[test]
fn nonnumeric_handover_and_decision_ids_round_trip() {
    use crate::storediff::StoreAdapter;
    let mut store = WorkStore::new_workflow().unwrap();
    // Register IDs as a prior projection would, then use the resulting Nat
    // arguments to create and consume the same durable handover.
    let mut known = json!({"tasks":[],"attempts":[],"leases":[],"cancellations":[],"appliedDecisions":[],"handovers":[["handover-ulid",{}]]});
    store.ids.borrow_mut().project(&mut known);
    let handover = known["handovers"][0][0].as_str().unwrap().parse().unwrap();
    store.apply(&Op::AuthorizeLaunch { id: 2 }).unwrap();
    store
        .apply(&Op::SealHandover {
            task_id: 1,
            attempt_id: 2,
            handover_id: handover,
        })
        .unwrap();
    store
        .apply(&Op::GrantTakeover {
            id: handover,
            successor: 4,
        })
        .unwrap();
    let projected = store.snapshot().unwrap();
    assert_eq!(
        projected.tables["handovers"][0]["id"],
        CanonValue::Int(handover.to_string())
    );
    store
        .store
        .transaction(|tx| {
            let raw: String = tx
                .connection()
                .query_row("SELECT id FROM work_handovers", [], |row| row.get(0))
                .unwrap();
            assert_eq!(raw, "handover-ulid");
            Ok(())
        })
        .unwrap();

    let mut store = WorkStore::new_needs_decision().unwrap();
    let mut known = json!({"tasks":[],"attempts":[],"leases":[],"cancellations":[],"appliedDecisions":[["decision-ulid",{}]],"handovers":[]});
    store.ids.borrow_mut().project(&mut known);
    let id = known["appliedDecisions"][0][0]
        .as_str()
        .unwrap()
        .parse()
        .unwrap();
    let decision = json!({"taskId":"1","kind":{"kind":"reject","fields":{}},"producer":{"kind":"human","fields":{}},"payload":"0","createdAt":"0","result":{"kind":"failed","fields":{}}});
    store.apply(&Op::ApplyDecision { id, decision }).unwrap();
    let projected = store.snapshot().unwrap();
    assert_eq!(
        projected.tables["appliedDecisions"][0]["id"],
        CanonValue::Int(id.to_string())
    );
    store
        .store
        .transaction(|tx| {
            let raw: String = tx
                .connection()
                .query_row(
                    "SELECT decision_id FROM work_decision_applications",
                    [],
                    |row| row.get(0),
                )
                .unwrap();
            assert_eq!(raw, "decision-ulid");
            Ok(())
        })
        .unwrap();
}
