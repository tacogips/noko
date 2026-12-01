use super::*;

#[test]
fn empty_legacy_continuation_requires_admitted_graph() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut running = snapshot(SOURCE_SESSION, SessionStatus::Running);
    running.current_step_id = Some(noko_workflow::model::StepId::new("next").unwrap());
    admit_continuation(&root, &running);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let mut suspended = running.clone();
    suspended.status = SessionStatus::Suspended;
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let packet = packet(json!({"kind":"operatorMove"}));
    report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&packet))).unwrap();
    let (_, restored) = report::read_suspension_candidate(&tx, &id, 5, now())
        .unwrap()
        .unwrap();
    assert_eq!(restored, packet);
    txn.commit().unwrap();
}

#[test]
fn suspension_evidence_is_atomic_attempt_bound_and_replayable() {
    for scenario in ["success", "stale", "foreign", "collision", "missing"] {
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
        let running = snapshot(SOURCE_SESSION, SessionStatus::Running);
        if scenario != "missing" {
            session::save(&tx, &running).unwrap();
        }
        let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
        let mut candidate = packet(json!({"kind":"operatorMove"}));
        if scenario == "foreign" {
            candidate
                .properties
                .insert("fromAttemptId".into(), json!("foreign"));
            candidate = candidate.sealed().unwrap();
        }
        if scenario == "collision" {
            txn.execute(
                "INSERT INTO work_evidence VALUES(?1,'task',?2,'{}')",
                params![
                    format!("evidence-suspension-candidate-{PREDECESSOR}"),
                    SOURCE_SESSION
                ],
            )
            .unwrap();
        }
        let mut input = source_report(&id, &suspended, Some(&candidate));
        if scenario == "stale" {
            input.fence = 4;
        }
        let before: i64 = txn
            .query_row("SELECT count(*) FROM work_evidence", [], |r| r.get(0))
            .unwrap();
        if scenario == "success" {
            assert!(report::authorize(&tx, &input).is_err());
        }
        let result = report::stage_suspension(&tx, &input);
        if scenario == "success" {
            result.unwrap();
            report::stage_suspension(&tx, &input).unwrap();
            let (actual, actual_packet) = report::read_suspension_candidate(&tx, &id, 5, input.now)
                .unwrap()
                .unwrap();
            assert_eq!(actual, suspended);
            assert_eq!(
                serde_json::to_value(actual_packet).unwrap(),
                serde_json::to_value(&candidate).unwrap()
            );
            let count: i64 = txn
                .query_row("SELECT count(*) FROM work_evidence", [], |r| r.get(0))
                .unwrap();
            assert_eq!(count, before + 1);
            assert!(report::authorize(&tx, &input).unwrap().is_none());
            let other = packet(json!({"kind":"inactivity"}));
            let changed = source_report(&id, &suspended, Some(&other));
            assert!(report::stage_suspension(&tx, &changed).is_err());
            assert_eq!(session::load(&tx, &running.session_id).unwrap(), suspended);
        } else {
            assert!(result.is_err(), "{scenario}");
            let count: i64 = txn
                .query_row("SELECT count(*) FROM work_evidence", [], |r| r.get(0))
                .unwrap();
            assert_eq!(count, before, "{scenario}");
            if scenario == "missing" {
                assert!(session::load(&tx, &running.session_id).is_err());
            } else {
                assert_eq!(
                    session::load(&tx, &running.session_id).unwrap(),
                    running,
                    "{scenario}"
                );
            }
        }
        txn.commit().unwrap();
    }
}

#[test]
fn deferred_request_stages_only_owned_drained_boundary() {
    use noko_work::workstore::request::HandoverRequest;
    use noko_workflow::model::{StepId, WorkflowGraph};

    for scenario in [
        "success",
        "stale",
        "foreign",
        "immediate",
        "changed",
        "missing",
        "nonempty_variables",
        "nonempty_metadata",
        "host_marker",
    ] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        fixture(&root);
        let mut initial = snapshot(SOURCE_SESSION, SessionStatus::Running);
        initial.current_step_id = Some(StepId::new("next").unwrap());
        admit_continuation(&root, &initial);
        let mut db = noko_store_sqlite::schema::open(&root).unwrap();
        let txn = db
            .connection_mut()
            .transaction_with_behavior(Immediate)
            .unwrap();
        let tx = Tx::new(&txn);
        let mut running = snapshot(SOURCE_SESSION, SessionStatus::Running);
        let step = StepId::new("next").unwrap();
        running.current_step_id = Some(step.clone());
        if scenario == "nonempty_variables" {
            running.variables = json!({"ordinary_key": "unclassified"});
        }
        if scenario == "nonempty_metadata" {
            running.metadata = json!({"ordinary_key": "unclassified"});
        }
        if scenario == "host_marker" {
            running.metadata = json!({"_nokoWorkDefaultTimeout": {"version":1,"mode":"none"}});
        }
        session::save(&tx, &running).unwrap();
        let mut suspended = running.clone();
        suspended.status = SessionStatus::Suspended;
        let request = HandoverRequest {
            request_id: "request".into(),
            task_id: "task".into(),
            attempt_id: if scenario == "foreign" {
                "foreign"
            } else {
                PREDECESSOR
            }
            .into(),
            reason: "move".into(),
            immediate: scenario == "immediate",
            target: None,
            sinks: vec![],
            requested_at: now(),
            authored_envelope: None,
        };
        if scenario != "missing" {
            txn.execute(
                "INSERT INTO work_handover_requests VALUES('request',?1,0,?2)",
                params![SOURCE_SESSION, serde_json::to_string(&request).unwrap()],
            )
            .unwrap();
        }
        if scenario == "changed" {
            suspended.variables = json!({"altered":true});
        }
        let graph = WorkflowGraph {
            steps: vec![step],
            transitions: vec![],
        };
        let id = AttemptId::new(PREDECESSOR).unwrap();
        let input = report::RequestedSuspensionInput {
            attempt_id: &id,
            fence: if scenario == "stale" { 4 } else { 5 },
            lease_credential: SOURCE_SECRET,
            expected: &running,
            suspended: &suspended,
            graph: &graph,
            now: now() + TimeDelta::seconds(2),
        };
        let result = report::stage_requested_suspension(&tx, &input);
        match scenario {
            "success" | "host_marker" => {
                let packet = result.unwrap().unwrap();
                assert_eq!(packet.contract.properties["resumeStepId"], "next");
                assert_eq!(packet.properties["fromAttemptId"], PREDECESSOR);
                assert_eq!(packet.canonical_digest().unwrap(), packet.digest);
                assert_eq!(
                    report::read_suspension_candidate(&tx, &id, 5, input.now)
                        .unwrap()
                        .unwrap()
                        .0,
                    suspended
                );
            }
            "immediate" | "missing" => assert!(result.unwrap().is_none()),
            _ => assert!(result.is_err(), "{scenario}"),
        }
        if scenario != "success" && scenario != "host_marker" {
            assert_eq!(session::load(&tx, &running.session_id).unwrap(), running);
            let count: i64 = txn.query_row(
                "SELECT count(*) FROM work_evidence WHERE id LIKE 'evidence-suspension-candidate-%'",
                [], |row| row.get(0),
            ).unwrap();
            assert_eq!(count, 0, "{scenario}");
        }
        txn.commit().unwrap();
    }
}

#[test]
fn takeover_continuation_requires_live_successor_and_verified_packet() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut running = snapshot(SOURCE_SESSION, SessionStatus::Running);
    running.current_step_id = Some(noko_workflow::model::StepId::new("next").unwrap());
    admit_continuation(&root, &running);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    let mut suspended = running.clone();
    suspended.status = SessionStatus::Suspended;
    let packet = packet(json!({"kind":"operatorMove"}));
    session::save(&tx, &running).unwrap();
    report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&packet))).unwrap();
    report::reconcile(&tx, source_report(&id, &suspended, Some(&packet))).unwrap();
    let winner = reserve(&tx, "successor", &[]).unwrap();
    let at = now() + TimeDelta::seconds(4);
    let read = |fence, token: &[u8]| {
        report::read_takeover_continuation(&tx, &winner.attempt.id, fence, token, at)
    };
    assert_eq!(
        read(winner.fence, SUCCESSOR_SECRET).unwrap().unwrap(),
        packet
    );
    assert!(read(winner.fence, SOURCE_SECRET).is_err());
    assert!(read(winner.fence - 1, SUCCESSOR_SECRET).is_err());
    // Even a correctly resealed legacy packet cannot introduce unclassified state.
    let mut unsafe_packet = packet.clone();
    unsafe_packet
        .contract
        .properties
        .insert("variables".into(), json!({"untrusted": "value"}));
    let unsafe_packet = unsafe_packet.sealed().unwrap();
    txn.execute(
        "UPDATE work_handovers SET payload_json=?1,digest=?2 WHERE id='handover'",
        params![
            serde_json::to_string(&unsafe_packet).unwrap(),
            unsafe_packet.digest
        ],
    )
    .unwrap();
    assert!(read(winner.fence, SUCCESSOR_SECRET).is_err());
    assert_eq!(
        session::load(&tx, &suspended.session_id).unwrap().variables,
        json!({})
    );
    txn.execute(
        "UPDATE work_handovers SET digest='tampered' WHERE id='handover'",
        [],
    )
    .unwrap();
    assert!(read(winner.fence, SUCCESSOR_SECRET).is_err());
    txn.commit().unwrap();
}

#[test]
fn secret_shaped_state_is_rejected_before_staging() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fixture(&root);
    let mut running = snapshot(SOURCE_SESSION, SessionStatus::Running);
    running.current_step_id = Some(noko_workflow::model::StepId::new("next").unwrap());
    admit_continuation(&root, &running);
    let mut db = noko_store_sqlite::schema::open(&root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    let id = AttemptId::new(PREDECESSOR).unwrap();
    session::save(&tx, &running).unwrap();
    let mut suspended = running.clone();
    suspended.status = SessionStatus::Suspended;
    let mut malicious = packet(json!({"kind":"operatorMove"}));
    malicious
        .contract
        .properties
        .insert("remainingSteps".into(), json!(["next"]));
    malicious.contract.properties.insert(
        "continuation".into(),
        noko_work::handover::continuation::classify(&json!({}), &json!({})).unwrap(),
    );
    malicious.contract.properties.insert(
        "variables".into(),
        json!({"priorReviewFeedback":{"apiToken":"synthetic-secret"}}),
    );
    malicious = malicious.sealed().unwrap();
    assert!(
        report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&malicious))).is_err()
    );
    let mut malicious_reason = packet(json!({"kind":"operatorMove", "message":"synthetic-secret"}));
    malicious_reason
        .contract
        .properties
        .insert("remainingSteps".into(), json!(["next"]));
    malicious_reason.contract.properties.insert(
        "continuation".into(),
        noko_work::handover::continuation::classify(&json!({}), &json!({})).unwrap(),
    );
    malicious_reason = malicious_reason.sealed().unwrap();
    assert!(
        report::stage_suspension(
            &tx,
            &source_report(&id, &suspended, Some(&malicious_reason))
        )
        .is_err()
    );
    let mut malicious_extra = packet(json!({"kind":"operatorMove"}));
    malicious_extra
        .contract
        .properties
        .insert("remainingSteps".into(), json!(["next"]));
    malicious_extra.contract.properties.insert(
        "continuation".into(),
        noko_work::handover::continuation::classify(&json!({}), &json!({})).unwrap(),
    );
    malicious_extra
        .contract
        .properties
        .insert("unknown".into(), json!("synthetic-secret"));
    malicious_extra = malicious_extra.sealed().unwrap();
    assert!(
        report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&malicious_extra)))
            .is_err()
    );
    let count: i64 = txn
        .query_row(
            "SELECT count(*) FROM work_evidence WHERE id LIKE 'evidence-suspension-candidate-%'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(count, 0);
    let persisted = session::load(&tx, &running.session_id).unwrap();
    assert_eq!(persisted, running);
    assert!(
        !serde_json::to_string(&persisted)
            .unwrap()
            .contains("synthetic-secret")
    );
    let leaks: i64 = txn
        .query_row(
            "SELECT count(*) FROM work_evidence WHERE instr(payload_json, 'synthetic-secret') > 0",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(leaks, 0);
    let count: i64 = txn
        .query_row("SELECT count(*) FROM work_handovers", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, 0);
    txn.commit().unwrap();
}

#[test]
fn generic_handover_state_is_not_restored_as_continuation() {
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
    let running = snapshot(SOURCE_SESSION, SessionStatus::Running);
    let suspended = snapshot(SOURCE_SESSION, SessionStatus::Suspended);
    session::save(&tx, &running).unwrap();
    let mut generic =
        packet(json!({"kind":"userPresenceRequired","presence":{"traits":["screen"]}}));
    generic
        .contract
        .properties
        .insert("variables".into(), json!({"untrusted":"value"}));
    generic
        .contract
        .properties
        .insert("metadata".into(), json!({"untrusted":"value"}));
    let generic = generic.sealed().unwrap();
    report::stage_suspension(&tx, &source_report(&id, &suspended, Some(&generic))).unwrap();
    report::reconcile(&tx, source_report(&id, &suspended, Some(&generic))).unwrap();
    let winner = reserve(&tx, "successor", &["screen".into()]).unwrap();
    assert!(
        report::read_takeover_continuation(
            &tx,
            &winner.attempt.id,
            winner.fence,
            SUCCESSOR_SECRET,
            now() + TimeDelta::seconds(4)
        )
        .unwrap()
        .is_none()
    );
    assert_eq!(
        session::load(&tx, &suspended.session_id).unwrap().variables,
        json!({})
    );
    txn.commit().unwrap();
}
