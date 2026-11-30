use super::*;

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
