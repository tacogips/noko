use super::*;
use noko_sqlitex::turso::params;

#[test]
fn release_rejects_non_takeover_attempt() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let attempt = AttemptId::new(PREDECESSOR).unwrap();
    assert!(matches!(
        takeover::release_snapshotless(
            &tx,
            takeover::ReleaseInput {
                attempt_id: &attempt,
                fence: 5,
                lease_credential: SOURCE_SECRET,
                now: now(),
            }
        ),
        Err(TransitionError::Conflict)
    ));
}

#[test]
fn release_fences_reservation_restores_handover_and_allows_retry() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
    let packet = packet(json!({"kind":"operatorMove"}));
    session::save(&tx, &snapshot(SOURCE_SESSION, SessionStatus::Running)).unwrap();
    report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&packet))).unwrap();
    report::reconcile(&tx, source_report(&id, &suspended, Some(&packet))).unwrap();
    let winner = reserve(&tx, "release-me", &[]).unwrap();
    let release = |secret, fence| takeover::ReleaseInput {
        attempt_id: &winner.attempt.id,
        fence,
        lease_credential: secret,
        now: now() + TimeDelta::seconds(4),
    };
    assert!(matches!(
        takeover::release_snapshotless(&tx, release(SOURCE_SECRET, winner.fence)),
        Err(TransitionError::Unauthorized)
    ));
    assert!(matches!(
        takeover::release_snapshotless(&tx, release(SUCCESSOR_SECRET, winner.fence - 1)),
        Err(TransitionError::Conflict)
    ));
    takeover::release_snapshotless(&tx, release(SUCCESSOR_SECRET, winner.fence)).unwrap();
    assert!(matches!(
        takeover::release_snapshotless(&tx, release(SUCCESSOR_SECRET, winner.fence)),
        Err(TransitionError::Conflict)
    ));
    assert!(
        !lease::heartbeat(
            &tx,
            &winner.attempt.session_id,
            winner.fence,
            now() + TimeDelta::seconds(5),
            now() + TimeDelta::minutes(1)
        )
        .unwrap()
    );
    let state: (String, i64, String) = txn.query_row("SELECT t.state,t.fence,h.status FROM work_tasks t JOIN work_handovers h ON h.task_id=t.id WHERE t.id='task'", [], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).unwrap();
    assert_eq!(state, ("waiting".into(), 8, "sealed".into()));
    let retry = reserve(&tx, "retry", &[]).unwrap();
    assert_eq!(retry.attempt.generation, winner.attempt.generation + 1);
    assert!(matches!(
        report::read_takeover_continuation(
            &tx,
            &retry.attempt.id,
            retry.fence,
            SUCCESSOR_SECRET,
            now() + TimeDelta::seconds(5),
        ),
        Ok(None)
    ));
    txn.execute(
        "DELETE FROM work_evidence WHERE id=?1",
        params![format!("evidence-takeover-release-{}", winner.attempt.id)],
    )
    .unwrap();
    assert!(matches!(
        report::read_takeover_continuation(
            &tx,
            &retry.attempt.id,
            retry.fence,
            SUCCESSOR_SECRET,
            now() + TimeDelta::seconds(5),
        ),
        Err(TransitionError::Conflict)
    ));
    txn.commit().unwrap();
}

#[test]
fn release_rejects_existing_snapshot() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
    let packet = packet(json!({"kind":"operatorMove"}));
    session::save(&tx, &snapshot(SOURCE_SESSION, SessionStatus::Running)).unwrap();
    report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&packet))).unwrap();
    report::reconcile(&tx, source_report(&id, &suspended, Some(&packet))).unwrap();
    let winner = reserve(&tx, "has-snapshot", &[]).unwrap();
    session::save(
        &tx,
        &snapshot(&winner.attempt.session_id, SessionStatus::Running),
    )
    .unwrap();
    assert!(matches!(
        takeover::release_snapshotless(
            &tx,
            takeover::ReleaseInput {
                attempt_id: &winner.attempt.id,
                fence: winner.fence,
                lease_credential: SUCCESSOR_SECRET,
                now: now() + TimeDelta::seconds(4)
            }
        ),
        Err(TransitionError::Unauthorized)
    ));
    let state: String = txn
        .query_row(
            "SELECT state FROM work_leases WHERE session_id=?1",
            params![&winner.attempt.session_id],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(state, "active");
}

#[test]
fn scheduled_answer_reservation_is_restored_and_reusable() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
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
        kind: DecisionKind::Answer {
            handover_id: HandoverId::new("handover").unwrap(),
            question_id: "approval".into(),
            answer: json!({"ok":true}),
        },
        producer: DecisionProducer::Human,
        reason: "synthetic".into(),
        caused_by: Vec::new(),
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
    let winner = reserve(&tx, "scheduled-release", &[]).unwrap();
    assert!(matches!(
        takeover::release_snapshotless(
            &tx,
            takeover::ReleaseInput {
                attempt_id: &winner.attempt.id,
                fence: winner.fence,
                lease_credential: SUCCESSOR_SECRET,
                now: winner.expires_at
            }
        ),
        Err(TransitionError::Unauthorized)
    ));
    takeover::release_snapshotless(
        &tx,
        takeover::ReleaseInput {
            attempt_id: &winner.attempt.id,
            fence: winner.fence,
            lease_credential: SUCCESSOR_SECRET,
            now: now() + TimeDelta::seconds(4),
        },
    )
    .unwrap();
    let state: (String, i64) = txn.query_row("SELECT t.state,p.consumed FROM work_tasks t JOIN work_pending_reservations p ON p.task_id=t.id WHERE t.id='task'", [], |r| Ok((r.get(0)?,r.get(1)?))).unwrap();
    assert_eq!(state, ("scheduled".into(), 0));
    assert_eq!(
        reserve(&tx, "scheduled-retry", &[]).unwrap().answer,
        Some(answer)
    );
}

#[test]
fn release_after_node_start_before_snapshot_restores_task() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
    let packet = packet(json!({"kind":"operatorMove"}));
    session::save(&tx, &snapshot(SOURCE_SESSION, SessionStatus::Running)).unwrap();
    report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&packet))).unwrap();
    report::reconcile(&tx, source_report(&id, &suspended, Some(&packet))).unwrap();
    let winner = reserve(&tx, "started-release", &[]).unwrap();
    launch::mark_node_started(
        &tx,
        &winner.attempt.session_id,
        now() + TimeDelta::seconds(4),
    )
    .unwrap();
    takeover::release_snapshotless(
        &tx,
        takeover::ReleaseInput {
            attempt_id: &winner.attempt.id,
            fence: winner.fence,
            lease_credential: SUCCESSOR_SECRET,
            now: now() + TimeDelta::seconds(5),
        },
    )
    .unwrap();
    let state: (String, String, String) = txn.query_row("SELECT t.state,a.state,l.state FROM work_tasks t JOIN work_attempts a ON a.task_id=t.id JOIN work_leases l ON l.session_id=a.session_id WHERE a.session_id=?1", params![&winner.attempt.session_id], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).unwrap();
    assert_eq!(
        state,
        ("waiting".into(), "reconciled".into(), "released".into())
    );
    assert!(reserve(&tx, "started-retry", &[]).is_ok());
}

#[test]
fn two_snapshotless_failures_require_each_intervening_release() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
    let packet = packet(json!({"kind":"operatorMove"}));
    session::save(&tx, &snapshot(SOURCE_SESSION, SessionStatus::Running)).unwrap();
    report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&packet))).unwrap();
    report::reconcile(&tx, source_report(&id, &suspended, Some(&packet))).unwrap();
    let mut released = Vec::new();
    for name in ["failed-first", "failed-second"] {
        let attempt = reserve(&tx, name, &[]).unwrap();
        takeover::release_snapshotless(
            &tx,
            takeover::ReleaseInput {
                attempt_id: &attempt.attempt.id,
                fence: attempt.fence,
                lease_credential: SUCCESSOR_SECRET,
                now: now() + TimeDelta::seconds(4),
            },
        )
        .unwrap();
        released.push(attempt);
    }
    let retry = reserve(&tx, "third-retry", &[]).unwrap();
    assert_eq!(retry.attempt.generation, released[0].attempt.generation + 2);
    let read = || {
        report::read_takeover_continuation(
            &tx,
            &retry.attempt.id,
            retry.fence,
            SUCCESSOR_SECRET,
            now() + TimeDelta::seconds(5),
        )
    };
    assert!(matches!(read(), Ok(None)));
    for failed in &released {
        let evidence = format!("evidence-takeover-release-{}", failed.attempt.id);
        let row: (String, String, String) = txn
            .query_row(
                "SELECT task_id,session_id,payload_json FROM work_evidence WHERE id=?1",
                params![&evidence],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        txn.execute("DELETE FROM work_evidence WHERE id=?1", params![&evidence])
            .unwrap();
        assert!(matches!(read(), Err(TransitionError::Conflict)));
        txn.execute(
            "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
            noko_sqlitex::turso::params![evidence, row.0, row.1, row.2],
        )
        .unwrap();
    }
    assert!(matches!(read(), Ok(None)));
}

#[test]
fn release_credential_guards_persisted_state_and_reclaim() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
    let packet = packet(json!({"kind":"operatorMove"}));
    session::save(&tx, &snapshot(SOURCE_SESSION, SessionStatus::Running)).unwrap();
    report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&packet))).unwrap();
    report::reconcile(&tx, source_report(&id, &suspended, Some(&packet))).unwrap();
    let winner = reserve(&tx, "security-release", &[]).unwrap();
    txn.commit().unwrap();

    let read_state = || {
        let reopened = noko_store_sqlite::schema::open(&root).unwrap();
        reopened.connection().query_row(
            "SELECT t.state,t.fence,a.state,l.state,l.fence,h.status FROM work_tasks t JOIN work_attempts a ON a.task_id=t.id JOIN work_leases l ON l.session_id=a.session_id JOIN work_handovers h ON h.task_id=t.id WHERE a.session_id=?1",
            params![&winner.attempt.session_id],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?, r.get::<_, String>(2)?, r.get::<_, String>(3)?, r.get::<_, i64>(4)?, r.get::<_, String>(5)?)),
        ).unwrap()
    };
    let before = read_state();
    assert_eq!(
        (&*before.0, &*before.3, &*before.5),
        ("running", "active", "transferred")
    );

    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    assert!(matches!(
        takeover::release_snapshotless(
            &Tx::new(&txn),
            takeover::ReleaseInput {
                attempt_id: &winner.attempt.id,
                fence: winner.fence,
                lease_credential: SOURCE_SECRET,
                now: now() + TimeDelta::seconds(4),
            }
        ),
        Err(TransitionError::Unauthorized)
    ));
    txn.commit().unwrap();
    assert_eq!(read_state(), before);

    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    assert!(reserve(&Tx::new(&txn), "premature-retry", &[]).is_err());
    drop(txn);
    assert_eq!(read_state(), before);

    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    takeover::release_snapshotless(
        &Tx::new(&txn),
        takeover::ReleaseInput {
            attempt_id: &winner.attempt.id,
            fence: winner.fence,
            lease_credential: SUCCESSOR_SECRET,
            now: now() + TimeDelta::seconds(4),
        },
    )
    .unwrap();
    txn.commit().unwrap();
    let released = read_state();
    assert_eq!(
        (&*released.0, &*released.2, &*released.3, &*released.5),
        ("waiting", "reconciled", "released", "sealed")
    );
    assert!(released.1 > before.1);

    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let retry = reserve(&Tx::new(&txn), "security-retry", &[]).unwrap();
    assert_eq!(retry.attempt.generation, winner.attempt.generation + 1);
    txn.commit().unwrap();
    let reopened = noko_store_sqlite::schema::open(&root).unwrap();
    let state: (String, String) = reopened.connection().query_row(
        "SELECT a.state,l.state FROM work_attempts a JOIN work_leases l ON l.session_id=a.session_id WHERE a.session_id=?1",
        params![&retry.attempt.session_id], |r| Ok((r.get(0)?, r.get(1)?)),
    ).unwrap();
    assert_eq!(state.1, "active");
    assert_eq!(read_state().3, "released");
}
