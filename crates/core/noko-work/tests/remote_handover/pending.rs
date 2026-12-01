use super::*;

fn prepare(root: &Path) {
    fixture(root);
    let mut db = noko_store_sqlite::schema::open(root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
    let packet = packet(
        json!({"kind":"userInputRequired","question":{"id":"approval","answerSchema":{"type":"object"}}}),
    );
    session::save(&tx, &snapshot(SOURCE_SESSION, SessionStatus::Running)).unwrap();
    report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&packet))).unwrap();
    report::reconcile(&tx, source_report(&id, &suspended, Some(&packet))).unwrap();
    let answer = Decision {
        id: DecisionId::new("answer").unwrap(),
        task_id: TaskId::new("task").unwrap(),
        attempt_id: Some(id),
        producer: DecisionProducer::Human,
        kind: DecisionKind::Answer {
            handover_id: HandoverId::new("handover").unwrap(),
            question_id: "approval".into(),
            answer: json!({}),
        },
        reason: "synthetic".into(),
        caused_by: vec![],
        created_at: now(),
    };
    handover::record_answer(
        &tx,
        &answer,
        handover::AnswerIds {
            evidence_id: "answer-evidence",
            reservation_id: "answer-reservation",
        },
        &ValidatorOptions::default(),
    )
    .unwrap();
    txn.commit().unwrap();
}

#[test]
fn pending_provenance_survives_reopen_and_rejects_mismatches_without_mutation() {
    for mutation in [
        "missing_row",
        "missing_answer",
        "wrong_decision",
        "wrong_kind",
        "wrong_handover",
        "wrong_decision_session",
        "wrong_source",
        "wrong_session",
        "wrong_digest",
        "wrong_version",
        "partial",
    ] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        prepare(&root);
        let mut db = noko_store_sqlite::schema::open(&root).unwrap();
        let txn = db
            .connection_mut()
            .transaction_with_behavior(Immediate)
            .unwrap();
        let sql = match mutation {
            "missing_row" => "DELETE FROM work_pending_reservations",
            "missing_answer" => "DELETE FROM work_decisions WHERE id='answer'",
            "wrong_decision" => {
                "UPDATE work_pending_reservations SET payload_json=json_set(payload_json,'$.decisionId','wrong')"
            }
            "wrong_kind" => {
                "UPDATE work_pending_reservations SET payload_json=json_set(payload_json,'$.kind','other')"
            }
            "wrong_handover" => {
                "UPDATE work_pending_reservations SET payload_json=json_set(payload_json,'$.handoverId','other')"
            }
            "wrong_decision_session" => {
                "UPDATE work_decisions SET session_id=NULL WHERE id='answer'"
            }
            "wrong_source" => {
                "UPDATE work_pending_reservations SET payload_json=json_set(payload_json,'$.fromAttemptId','wrong')"
            }
            "wrong_session" => {
                "UPDATE work_pending_reservations SET payload_json=json_set(payload_json,'$.fromSessionId','wrong')"
            }
            "wrong_digest" => {
                "UPDATE work_pending_reservations SET payload_json=json_set(payload_json,'$.handoverDigest','wrong')"
            }
            "wrong_version" => {
                "UPDATE work_pending_reservations SET payload_json=json_set(payload_json,'$.scheduledVersion',999)"
            }
            _ => {
                "UPDATE work_pending_reservations SET payload_json=json_remove(payload_json,'$.fromSessionId')"
            }
        };
        txn.execute(sql, []).unwrap();
        assert!(
            matches!(
                reserve(&Tx::new(&txn), "rejected", &[]),
                Err(TransitionError::Conflict)
            ),
            "{mutation}"
        );
        assert_eq!(
            txn.query_row(
                "SELECT status FROM work_handovers WHERE id='handover'",
                [],
                |r| r.get::<_, String>(0)
            )
            .unwrap(),
            "sealed"
        );
        assert_eq!(
            txn.query_row(
                "SELECT count(*) FROM work_attempts WHERE session_id='rejected'",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            0
        );
        txn.rollback().unwrap();
        drop(db);
        let mut reopened = noko_store_sqlite::schema::open(&root).unwrap();
        let txn = reopened
            .connection_mut()
            .transaction_with_behavior(Immediate)
            .unwrap();
        assert!(
            reserve(&Tx::new(&txn), "accepted", &[]).is_ok(),
            "{mutation}"
        );
        txn.commit().unwrap();
    }
}

#[test]
fn legacy_pending_requires_latest_answer() {
    for newer in [false, true] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        prepare(&root);
        let mut db = noko_store_sqlite::schema::open(&root).unwrap();
        let txn = db
            .connection_mut()
            .transaction_with_behavior(Immediate)
            .unwrap();
        txn.execute("UPDATE work_pending_reservations SET payload_json=json_remove(payload_json,'$.fromAttemptId','$.fromSessionId','$.handoverDigest','$.scheduledVersion')", []).unwrap();
        if newer {
            txn.execute("INSERT INTO work_decisions(id,task_id,session_id,payload_json) SELECT 'newer',task_id,session_id,payload_json FROM work_decisions WHERE id='answer'", []).unwrap();
        }
        let result = reserve(&Tx::new(&txn), "legacy", &[]);
        if newer {
            assert!(matches!(result, Err(TransitionError::Conflict)));
        } else {
            assert!(result.is_ok());
        }
    }
}
