use noko_formal_harness::storediff::{
    compare_ops,
    work::{Op, WorkOracle, WorkStore},
};
use std::{path::PathBuf, time::Duration};

const TAKEOVER_DIFFERENCE: &str = r#"snapshot differs: store=LogicalSnapshot { tables: {"appliedDecisions": [], "attempts": [{"id": Int("2"), "phase": Text("terminal"), "state": Text("reconciled"), "taskId": Int("1")}, {"id": Int("4"), "phase": Text("authorized"), "state": Text("prepared"), "taskId": Int("1")}], "cancellations": [], "handovers": [{"checkpointOk": Int("1"), "id": Int("3"), "questionsAnswered": Int("1"), "status": Text("consumed"), "successor": Int("4")}], "leases": [{"fence": Int("1"), "id": Int("2"), "state": Text("released")}, {"fence": Int("3"), "id": Int("4"), "state": Text("active")}], "tasks": [{"fence": Int("3"), "id": Int("1"), "state": Text("running")}]} }, oracle=LogicalSnapshot { tables: {"appliedDecisions": [], "attempts": [{"id": Int("2"), "phase": Text("terminal"), "state": Text("reconciled"), "taskId": Int("1")}], "cancellations": [], "handovers": [{"checkpointOk": Int("1"), "id": Int("3"), "questionsAnswered": Int("1"), "status": Text("consumed"), "successor": Int("4")}], "leases": [{"fence": Int("1"), "id": Int("2"), "state": Text("released")}], "tasks": [{"fence": Int("2"), "id": Int("1"), "state": Text("waiting")}]} }"#;

fn takeover_difference(successor: u64) -> String {
    TAKEOVER_DIFFERENCE.replace("Int(\"4\")", &format!("Int(\"{successor}\")"))
}

fn live_oracle() -> Option<WorkOracle> {
    let config = noko_formal_harness::config::HarnessConfig::from_pairs(
        std::env::vars().filter(|(key, _)| key.starts_with("NOKO_FORMAL_")),
    )
    .unwrap();
    if !config.live {
        eprintln!("skipping live work oracle test: NOKO_FORMAL_ORACLE is not enabled");
        return None;
    }
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let path = if config.oracle_bin.is_relative() {
        root.join(&config.oracle_bin)
    } else {
        config.oracle_bin
    };
    Some(
        WorkOracle::new(&path, Duration::from_millis(config.timeout_ms))
            .unwrap()
            .with_state(WorkStore::initial_state()),
    )
}

#[test]
fn reserved_attempt_authorization_matches_live_oracle() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let mut store = WorkStore::new().unwrap();
    compare_ops(
        &[Op::AuthorizeLaunch { id: 2 }, Op::AuthorizeLaunch { id: 2 }],
        &mut store,
        &mut oracle,
    )
    .unwrap();
}

#[test]
fn cancellation_of_missing_attempt_difference_is_visible() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let mut store = WorkStore::new().unwrap();
    let error = compare_ops(
        &[Op::RequestCancellation { id: 1 }],
        &mut store,
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"unmodeled\"), oracle=None"
    );
}

#[test]
fn repeated_cancellation_exposes_model_difference() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let mut store = WorkStore::new().unwrap();
    let error = compare_ops(
        &[
            Op::RequestCancellation { id: 2 },
            Op::RequestCancellation { id: 2 },
        ],
        &mut store,
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(error.step, 1);
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"cancelled\"), oracle=None"
    );
}

#[test]
fn recovery_matches_live_oracle() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let mut store = WorkStore::new().unwrap();
    compare_ops(&[Op::RecoverPreLaunch { id: 2 }], &mut store, &mut oracle).unwrap();
}

#[test]
fn orphan_fence_matches_live_oracle() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let mut store = WorkStore::new().unwrap();
    compare_ops(
        &[Op::FenceOrphan {
            task_id: 1,
            attempt_id: 2,
        }],
        &mut store,
        &mut oracle,
    )
    .unwrap();
}

#[test]
fn orphan_fence_inactive_lease_reports_backend_difference() {
    use noko_formal_harness::storediff::{RelOracle, StoreAdapter};
    let Some(oracle) = live_oracle() else {
        return;
    };
    let mut store = WorkStore::new_workflow().unwrap();
    store.apply(&Op::AuthorizeLaunch { id: 2 }).unwrap();
    store
        .apply(&Op::SealHandover {
            task_id: 1,
            attempt_id: 2,
            handover_id: 3,
        })
        .unwrap();
    let mut oracle = oracle.with_state(store.wire_state().unwrap());
    let before_store = store.snapshot().unwrap();
    let before_oracle = oracle.snapshot();
    let error = compare_ops(
        &[Op::FenceOrphan {
            task_id: 1,
            attempt_id: 2,
        }],
        &mut store,
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"unmodeled\"), oracle=Some(\"invalid\")"
    );
    assert_eq!(store.snapshot().unwrap(), before_store);
    assert_eq!(oracle.snapshot(), before_oracle);
}

#[test]
fn repeated_reconciliation_of_sealed_receipt_conflicts() {
    use noko_formal_harness::storediff::{RelOracle, StoreAdapter};
    let Some(oracle) = live_oracle() else { return };
    let mut store = WorkStore::new_workflow().unwrap();
    store.apply(&Op::AuthorizeLaunch { id: 2 }).unwrap();
    store
        .apply(&Op::SealHandover {
            task_id: 1,
            attempt_id: 2,
            handover_id: 3,
        })
        .unwrap();
    let mut oracle = oracle.with_state(store.wire_state().unwrap());
    let before_store = store.snapshot().unwrap();
    let before_oracle = oracle.snapshot();
    let error =
        compare_ops(&[Op::ReconcileAttempt { id: 2 }], &mut store, &mut oracle).unwrap_err();
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"conflict\"), oracle=None"
    );
    assert_eq!(store.snapshot().unwrap(), before_store);
    assert_eq!(oracle.snapshot(), before_oracle);
}

#[test]
fn committed_transcript_matches_manifest_sha256() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/formal/storediff");
    let manifest: serde_json::Value =
        serde_json::from_slice(&std::fs::read(root.join("work.manifest.json")).unwrap()).unwrap();
    let data = std::fs::read(root.join("work.jsonl")).unwrap();
    let digest = ring::digest::digest(&ring::digest::SHA256, &data);
    let hex: String = digest
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    assert_eq!(manifest["sha256"].as_str(), Some(hex.as_str()));
}

#[test]
fn committed_transcripts_replay_without_oracle() {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/formal/storediff/work.jsonl");
    let file = std::fs::File::open(path).unwrap();
    let transcripts =
        noko_formal_harness::storediff::transcript::read_jsonl::<Op>(std::io::BufReader::new(file))
            .unwrap();
    assert!(!transcripts.is_empty());
    for transcript in transcripts {
        noko_formal_harness::storediff::transcript::replay(
            &transcript,
            &mut WorkStore::from_fixture(transcript.starting_fixture.as_deref()).unwrap(),
            noko_formal_harness::storediff::catalog::WORK_DIVERGENCES,
        )
        .unwrap();
    }
}

#[test]
fn missing_takeover_matches_oracle() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let mut store = WorkStore::new().unwrap();
    compare_ops(
        &[Op::GrantTakeover {
            id: 3,
            successor: 4,
        }],
        &mut store,
        &mut oracle,
    )
    .unwrap();
}

#[test]
fn authorized_prestart_report_difference_is_visible() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let mut store = WorkStore::new().unwrap();
    let error = compare_ops(
        &[
            Op::AuthorizeLaunch { id: 2 },
            Op::ReconcileAttempt { id: 2 },
        ],
        &mut store,
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"conflict\"), oracle=None"
    );
}

#[test]
fn authorized_workflow_prestart_report_completes_in_rust_only() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let mut store = WorkStore::new_workflow().unwrap();
    let error = compare_ops(
        &[
            Op::AuthorizeLaunch { id: 2 },
            Op::ReconcileAttempt { id: 2 },
        ],
        &mut store,
        &mut oracle,
    )
    .unwrap_err();
    assert!(
        error.detail.starts_with("snapshot differs"),
        "{}",
        error.detail
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(id, _)| *id == "authorized_workflow_prestart_report")
    );
}

#[test]
fn system_decision_requires_human_admission() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let mut store = WorkStore::new().unwrap();
    let decision = serde_json::json!({"taskId":"1","kind":{"kind":"start","fields":{}},"producer":{"kind":"system","fields":{}},"payload":"7","createdAt":"10","result":{"kind":"running","fields":{}}});
    let error = compare_ops(
        &[Op::ApplyDecision { id: 3, decision }],
        &mut store,
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"invalid\"), oracle=None"
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(id, _)| *id == "system_decision_requires_human_admission")
    );
}

#[test]
fn seeded_live_work_sequences_shrink() {
    use noko_formal_harness::storediff::{RelOracle, StoreAdapter};
    use proptest::{
        prelude::*,
        test_runner::{Config, RngAlgorithm, TestCaseError, TestRng, TestRunner},
    };
    let config = noko_formal_harness::config::HarnessConfig::from_pairs(
        std::env::vars().filter(|(key, _)| key.starts_with("NOKO_FORMAL_")),
    )
    .unwrap();
    if !config.live {
        eprintln!("skipping live work property: NOKO_FORMAL_ORACLE is not enabled");
        return;
    }
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let oracle_path = if config.oracle_bin.is_relative() {
        root.join(&config.oracle_bin)
    } else {
        config.oracle_bin.clone()
    };
    let digest = ring::digest::digest(&ring::digest::SHA256, &config.seed.unwrap_or([0; 16]));
    let mut runner = TestRunner::new_with_rng(
        Config {
            cases: config.cases,
            failure_persistence: None,
            ..Config::default()
        },
        TestRng::from_seed(RngAlgorithm::ChaCha, digest.as_ref()),
    );
    let id = 1_u64..5;
    let op = prop_oneof![
        (id.clone(), id.clone()).prop_map(|(task_id, attempt_id)| Op::ReserveAttempt { task_id, attempt_id }),
        id.clone().prop_map(|id| Op::AuthorizeLaunch { id }),
        id.clone().prop_map(|id| Op::RecoverPreLaunch { id }),
        id.clone().prop_map(|id| Op::ReconcileAttempt { id }),
        id.clone().prop_map(|id| Op::RequestCancellation { id }),
        (id.clone(), id.clone()).prop_map(|(task_id, attempt_id)| Op::FenceOrphan { task_id, attempt_id }),
        (id.clone(), id.clone(), id.clone()).prop_map(|(task_id, attempt_id, handover_id)| Op::SealHandover { task_id, attempt_id, handover_id }),
        (id.clone(), id.clone(), 0_u8..4).prop_map(|(id, task_id, kind)| {
            let (kind, producer, result) = match kind {
                0 => ("start", "system", "running"),
                1 => ("accept", "human", "succeeded"),
                2 => ("reject", "human", "failed"),
                _ => ("rerun", "human", "scheduled"),
            };
            Op::ApplyDecision { id, decision: serde_json::json!({"taskId":task_id.to_string(),"kind":{"kind":kind,"fields":{}},"producer":{"kind":producer,"fields":{}},"payload":"0","createdAt":"0","result":{"kind":result,"fields":{}}}) }
        }),
        // Takeover creates a new attempt; reusing fixture attempt 2 triggers a
        // database uniqueness error instead of exercising a valid transition.
        (id.clone(), 4_u64..8).prop_map(|(id, successor)| Op::GrantTakeover { id, successor }),
    ];
    let sequences = prop_oneof![
        proptest::collection::vec(op.clone(), 1..8).prop_map(|ops| (false, ops)),
        proptest::collection::vec(op.clone(), 0..5).prop_map(|tail| {
            let mut ops = vec![
                Op::AuthorizeLaunch { id: 2 },
                Op::SealHandover {
                    task_id: 1,
                    attempt_id: 2,
                    handover_id: 3,
                },
                Op::GrantTakeover {
                    id: 3,
                    successor: 4,
                },
            ];
            ops.extend(tail);
            (false, ops)
        }),
        // Start at the shared sealed snapshot so random operations are exercised
        // even though sealing itself produces a known state divergence.
        proptest::collection::vec(op, 1..6).prop_map(|ops| (true, ops)),
        Just((
            true,
            vec![Op::GrantTakeover {
                id: 3,
                successor: 4
            }]
        )),
    ];
    runner.run(&sequences, |(sealed, ops)| {
        let mut store = WorkStore::new_workflow().map_err(TestCaseError::fail)?;
        let state = if sealed {
            store.apply(&Op::AuthorizeLaunch { id: 2 }).map_err(TestCaseError::fail)?;
            store.apply(&Op::SealHandover { task_id: 1, attempt_id: 2, handover_id: 3 }).map_err(TestCaseError::fail)?;
            store.wire_state().map_err(TestCaseError::fail)?
        } else { WorkStore::initial_state() };
        let mut oracle = WorkOracle::new(&oracle_path, Duration::from_millis(config.timeout_ms))
            .map_err(TestCaseError::fail)?
            .with_state(state);
        let initial_store = store.snapshot().map_err(TestCaseError::fail)?;
        let initial_oracle = oracle.snapshot();
        let sealed_initial = if sealed { Some(store.snapshot().map_err(TestCaseError::fail)?) } else { None };
        for (step, op) in ops.iter().enumerate() {
        let before_store = store.snapshot().map_err(TestCaseError::fail)?;
        let before_oracle = oracle.snapshot();
        match compare_ops(std::slice::from_ref(op), &mut store, &mut oracle) {
            Ok(()) => {},
            Err(error) => {
                let known = match (&ops[step], error.detail.as_str()) {
                    (Op::FenceOrphan { .. }, "error class differs: store=Some(\"unmodeled\"), oracle=Some(\"missing\")") => Some("orphan_missing_backend"),
                    (Op::FenceOrphan { task_id: 1, attempt_id: 2 }, "error class differs: store=Some(\"unmodeled\"), oracle=Some(\"invalid\")") if sealed_initial.as_ref() == Some(&before_store) => Some("orphan_inactive_backend"),
                    (Op::ReconcileAttempt { id: 2 }, "error class differs: store=Some(\"conflict\"), oracle=None") if sealed_initial.as_ref() == Some(&before_store) => Some("reconcile_sealed_receipt_conflict"),
                    (Op::ReserveAttempt { task_id: 1, attempt_id }, "error class differs: store=Some(\"conflict\"), oracle=None") if *attempt_id != 2 && sealed_initial.as_ref() == Some(&before_store) => Some("reserve_waiting_task"),
                    (Op::FenceOrphan { .. }, "error class differs: store=None, oracle=Some(\"missing\")") => Some("orphan_task_ignored"),
                    (Op::ReconcileAttempt { .. }, "error class differs: store=Some(\"unmodeled\"), oracle=Some(\"cancelled\")") => Some("cancelled_prestart_report"),
                    (Op::GrantTakeover { id: 3, successor }, detail)
                        if sealed_initial.as_ref() == Some(&before_store)
                            && (4..8).contains(successor)
                            && detail == takeover_difference(*successor) => Some("takeover_starts_successor"),
                    (Op::ApplyDecision { decision, .. }, "error class differs: store=Some(\"conflict\"), oracle=None") if decision.pointer("/producer/kind").and_then(serde_json::Value::as_str) == Some("human") => Some("human_decision_admission"),
                    (Op::SealHandover { .. }, "error class differs: store=None, oracle=Some(\"missing\")") => Some("seal_new_handover"),
                    (Op::SealHandover { .. }, "error class differs: store=Some(\"conflict\"), oracle=Some(\"missing\")") => Some("authorized_handover_missing"),
                    (Op::RequestCancellation { id }, "error class differs: store=Some(\"cancelled\"), oracle=None") if ops[..step].iter().any(|op| matches!(op, Op::RequestCancellation { id: previous } if previous == id)) => Some("repeated_cancellation"),
                    (Op::RequestCancellation { .. }, "error class differs: store=Some(\"unmodeled\"), oracle=None") => Some("cancellation_missing_attempt"),
                    (Op::ApplyDecision { decision, .. }, "error class differs: store=Some(\"invalid\"), oracle=Some(\"missing\")") if decision.pointer("/producer/kind").and_then(serde_json::Value::as_str) == Some("system") => Some("system_decision_missing_task"),
                    (Op::ApplyDecision { decision, .. }, "error class differs: store=Some(\"invalid\"), oracle=None") if decision.pointer("/producer/kind").and_then(serde_json::Value::as_str) == Some("system") => Some("system_decision_requires_human_admission"),
                    (Op::SealHandover { .. }, "error class differs: store=Some(\"invalid\"), oracle=Some(\"missing\")") => Some("seal_unknown_task_invalid"),
                    (Op::SealHandover { attempt_id: 2, .. }, "error class differs: store=Some(\"unmodeled\"), oracle=Some(\"missing\")") => Some("handover_requires_report_lease"),
                    (Op::AuthorizeLaunch { .. }, "error class differs: store=Some(\"invalid\"), oracle=Some(\"missing\")") => Some("authorize_missing_attempt"),
                    (Op::RecoverPreLaunch { id }, "error class differs: store=Some(\"invalid\"), oracle=None") if ops[..step].iter().any(|op| matches!(op, Op::RecoverPreLaunch { id: previous } if previous == id)) => Some("repeated_recovery_token"),
                    (Op::AuthorizeLaunch { id: 2 }, "error class differs: store=Some(\"invalid\"), oracle=None") if !sealed && before_store == initial_store && before_oracle == initial_oracle && ops[..step].iter().any(|op| matches!(op, Op::RecoverPreLaunch { id: 2 })) => Some("authorization_after_recovery"),
                    (Op::RecoverPreLaunch { .. }, "error class differs: store=Some(\"invalid\"), oracle=Some(\"missing\")") => Some("recover_missing_attempt"),
                    (Op::ReconcileAttempt { id }, "error class differs: store=Some(\"unmodeled\"), oracle=None") if !ops[..step].iter().any(|op| matches!(op, Op::AuthorizeLaunch { id: previous } if previous == id)) => Some("uncredentialed_prestart_report"),
                    (Op::ReconcileAttempt { id }, detail) if detail.starts_with("snapshot differs") && ops[..step].iter().any(|op| matches!(op, Op::AuthorizeLaunch { id: previous } if previous == id)) => Some("authorized_workflow_prestart_report"),
                    (Op::ReconcileAttempt { id }, "error class differs: store=Some(\"conflict\"), oracle=None") if ops[..step].iter().any(|op| matches!(op, Op::AuthorizeLaunch { id: previous } if previous == id)) => Some("authorized_prestart_report"),
                    _ => None,
                };
                if known.is_some_and(|name| noko_formal_harness::storediff::catalog::WORK_DIVERGENCES.iter().any(|(id, _)| *id == name)) {
                    let after_store = store.snapshot().map_err(TestCaseError::fail)?;
                    let after_oracle = oracle.snapshot();
                    if before_store != after_store || before_oracle != after_oracle {
                        return Ok(());
                    }
                } else {
                    return Err(TestCaseError::fail(format!("step {step}: {error}; ops={ops:?}")));
                }
            }
        }
        }
        Ok(())
    }).unwrap();
}

#[test]
fn human_terminal_decision_uses_durable_admission() {
    use noko_formal_harness::storediff::StoreAdapter;
    let mut store = WorkStore::new().unwrap();
    let before = store.snapshot().unwrap();
    let decision = serde_json::json!({
        "taskId":"1", "kind":{"kind":"reject","fields":{}},
        "producer":{"kind":"human","fields":{}}, "payload":"0",
        "createdAt":"0", "result":{"kind":"failed","fields":{}}
    });
    let error = store
        .apply(&Op::ApplyDecision { id: 3, decision })
        .unwrap_err();
    assert_eq!(error, "conflict");
    assert_eq!(store.snapshot().unwrap(), before);
}

#[test]
fn handover_staging_requires_authorized_lease() {
    use noko_formal_harness::storediff::StoreAdapter;
    let mut store = WorkStore::new().unwrap();
    let before = store.snapshot().unwrap();
    let error = store
        .apply(&Op::SealHandover {
            task_id: 1,
            attempt_id: 2,
            handover_id: 3,
        })
        .unwrap_err();
    assert_eq!(error, "unmodeled");
    assert_eq!(store.snapshot().unwrap(), before);
}

#[test]
fn handover_requires_report_lease() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let mut store = WorkStore::new().unwrap();
    let error = compare_ops(
        &[Op::SealHandover {
            task_id: 1,
            attempt_id: 2,
            handover_id: 3,
        }],
        &mut store,
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"unmodeled\"), oracle=Some(\"missing\")"
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(id, _)| *id == "handover_requires_report_lease")
    );
}

#[test]
fn authorize_missing_attempt_divergence() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let error = compare_ops(
        &[Op::AuthorizeLaunch { id: 3 }],
        &mut WorkStore::new().unwrap(),
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"invalid\"), oracle=Some(\"missing\")"
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(name, _)| *name == "authorize_missing_attempt")
    );
}

#[test]
fn recover_missing_attempt_divergence() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let error = compare_ops(
        &[Op::RecoverPreLaunch { id: 3 }],
        &mut WorkStore::new().unwrap(),
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"invalid\"), oracle=Some(\"missing\")"
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(name, _)| *name == "recover_missing_attempt")
    );
}

#[test]
fn system_decision_missing_task() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let decision = serde_json::json!({"taskId":"3","kind":{"kind":"start","fields":{}},"producer":{"kind":"system","fields":{}},"payload":"7","createdAt":"10","result":{"kind":"running","fields":{}}});
    let error = compare_ops(
        &[Op::ApplyDecision { id: 1, decision }],
        &mut WorkStore::new().unwrap(),
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"invalid\"), oracle=Some(\"missing\")"
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(name, _)| *name == "system_decision_missing_task")
    );
}

#[test]
fn uncredentialed_prestart_report() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let error = compare_ops(
        &[Op::ReconcileAttempt { id: 2 }],
        &mut WorkStore::new().unwrap(),
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"unmodeled\"), oracle=None"
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(name, _)| *name == "uncredentialed_prestart_report")
    );
}

#[test]
fn repeated_recovery_token() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let error = compare_ops(
        &[
            Op::RecoverPreLaunch { id: 2 },
            Op::RecoverPreLaunch { id: 2 },
        ],
        &mut WorkStore::new().unwrap(),
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(error.step, 1);
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"invalid\"), oracle=None"
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(name, _)| *name == "repeated_recovery_token")
    );
}

#[test]
fn additional_missing_paths_match_live_oracle() {
    let decision = serde_json::json!({"taskId":"3","kind":{"kind":"reject","fields":{}},"producer":{"kind":"human","fields":{}},"payload":"0","createdAt":"0","result":{"kind":"failed","fields":{}}});
    let sequences = [
        Op::ReserveAttempt {
            task_id: 3,
            attempt_id: 3,
        },
        Op::ReconcileAttempt { id: 3 },
        Op::SealHandover {
            task_id: 3,
            attempt_id: 3,
            handover_id: 3,
        },
        Op::ApplyDecision { id: 3, decision },
    ];
    for op in sequences {
        let Some(mut oracle) = live_oracle() else {
            return;
        };
        compare_ops(&[op], &mut WorkStore::new().unwrap(), &mut oracle).unwrap();
    }
}

#[test]
fn reachable_human_decision_matches_live_oracle() {
    let Some(oracle) = live_oracle() else { return };
    let decision = serde_json::json!({"taskId":"1","kind":{"kind":"reject","fields":{}},"producer":{"kind":"human","fields":{}},"payload":"0","createdAt":"0","result":{"kind":"failed","fields":{}}});
    compare_ops(
        &[Op::ApplyDecision { id: 3, decision }],
        &mut WorkStore::new_needs_decision().unwrap(),
        &mut oracle.with_state(WorkStore::needs_decision_state()),
    )
    .unwrap();
}

#[test]
fn seal_new_handover_divergence() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let ops = [
        Op::AuthorizeLaunch { id: 2 },
        Op::SealHandover {
            task_id: 1,
            attempt_id: 2,
            handover_id: 3,
        },
    ];
    let error =
        compare_ops(&ops, &mut WorkStore::new_workflow().unwrap(), &mut oracle).unwrap_err();
    assert_eq!(error.step, 1);
    assert_eq!(
        error.detail,
        "error class differs: store=None, oracle=Some(\"missing\")"
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(name, _)| *name == "seal_new_handover")
    );
}

#[test]
fn authorized_handover_missing_divergence() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let ops = [
        Op::AuthorizeLaunch { id: 2 },
        Op::SealHandover {
            task_id: 1,
            attempt_id: 2,
            handover_id: 3,
        },
    ];
    let error = compare_ops(&ops, &mut WorkStore::new().unwrap(), &mut oracle).unwrap_err();
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"conflict\"), oracle=Some(\"missing\")"
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(name, _)| *name == "authorized_handover_missing")
    );
}

#[test]
fn human_decision_admission_divergence() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let decision = serde_json::json!({"taskId":"1","kind":{"kind":"reject","fields":{}},"producer":{"kind":"human","fields":{}},"payload":"0","createdAt":"0","result":{"kind":"failed","fields":{}}});
    let error = compare_ops(
        &[Op::ApplyDecision { id: 3, decision }],
        &mut WorkStore::new().unwrap(),
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"conflict\"), oracle=None"
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(name, _)| *name == "human_decision_admission")
    );
}

#[test]
fn reserve_ready_task_divergence() {
    let Some(oracle) = live_oracle() else { return };
    let error = compare_ops(
        &[Op::ReserveAttempt {
            task_id: 1,
            attempt_id: 3,
        }],
        &mut WorkStore::new_ready().unwrap(),
        &mut oracle.with_state(WorkStore::ready_state()),
    )
    .unwrap_err();
    assert_eq!(
        error.detail,
        r#"snapshot differs: store=LogicalSnapshot { tables: {"appliedDecisions": [], "attempts": [{"id": Int("3"), "phase": Text("nodeStarted"), "state": Text("running"), "taskId": Int("1")}], "cancellations": [], "handovers": [], "leases": [{"fence": Int("1"), "id": Int("3"), "state": Text("active")}], "tasks": [{"fence": Int("1"), "id": Int("1"), "state": Text("running")}]} }, oracle=LogicalSnapshot { tables: {"appliedDecisions": [], "attempts": [{"id": Int("3"), "phase": Text("reserved"), "state": Text("prepared"), "taskId": Int("1")}], "cancellations": [], "handovers": [], "leases": [], "tasks": [{"fence": Int("0"), "id": Int("1"), "state": Text("ready")}]} }"#
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(name, _)| *name == "reserve_ready_task")
    );
}

#[test]
fn reachable_takeover_compares_live_oracle() {
    use noko_formal_harness::storediff::StoreAdapter;
    let Some(oracle) = live_oracle() else { return };
    let mut store = WorkStore::new_workflow().unwrap();
    store.apply(&Op::AuthorizeLaunch { id: 2 }).unwrap();
    store
        .apply(&Op::SealHandover {
            task_id: 1,
            attempt_id: 2,
            handover_id: 3,
        })
        .unwrap();
    let mut oracle = oracle.with_state(store.wire_state().unwrap());
    let result = compare_ops(
        &[Op::GrantTakeover {
            id: 3,
            successor: 4,
        }],
        &mut store,
        &mut oracle,
    );
    let error = result.unwrap_err();
    assert_eq!(error.detail, TAKEOVER_DIFFERENCE);
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(name, _)| *name == "takeover_starts_successor")
    );
}

#[test]
fn cancelled_prestart_report_divergence() {
    let Some(mut oracle) = live_oracle() else {
        return;
    };
    let error = compare_ops(
        &[
            Op::RequestCancellation { id: 2 },
            Op::ReconcileAttempt { id: 2 },
        ],
        &mut WorkStore::new_workflow().unwrap(),
        &mut oracle,
    )
    .unwrap_err();
    assert_eq!(error.step, 1);
    assert_eq!(
        error.detail,
        "error class differs: store=Some(\"unmodeled\"), oracle=Some(\"cancelled\")"
    );
    assert!(
        noko_formal_harness::storediff::catalog::WORK_DIVERGENCES
            .iter()
            .any(|(name, _)| *name == "cancelled_prestart_report")
    );
}
