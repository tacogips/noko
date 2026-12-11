//! Serializable seeded transcripts; replay does not require an oracle process.
use super::{ErrorClass, LogicalSnapshot, StoreAdapter};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::{io::BufRead, path::Path};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Step<O> {
    pub op: O,
    /// `None` denotes success; a string denotes the expected error class.
    pub error: Option<ErrorClass>,
    pub snapshot: LogicalSnapshot,
    /// A separately verified, named Rust/Lean mismatch, when the stores differ.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub divergence: Option<Divergence>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Divergence {
    pub name: String,
    pub store_error: Option<ErrorClass>,
    pub store_snapshot: LogicalSnapshot,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Transcript<O> {
    pub seed: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub starting_fixture: Option<String>,
    pub steps: Vec<Step<O>>,
}

pub fn read_jsonl<O: DeserializeOwned>(reader: impl BufRead) -> Result<Vec<Transcript<O>>, String> {
    reader
        .lines()
        .enumerate()
        .map(|(line, text)| {
            let text = text.map_err(|e| format!("line {}: {e}", line + 1))?;
            serde_json::from_str(&text).map_err(|e| format!("line {}: {e}", line + 1))
        })
        .collect()
}

pub fn replay<O, S: StoreAdapter<Op = O>>(
    transcript: &Transcript<O>,
    store: &mut S,
    divergences: &[(&str, &str)],
) -> Result<(), String> {
    for (index, step) in transcript.steps.iter().enumerate() {
        step.snapshot
            .validate()
            .map_err(|e| format!("step {index}: {e}"))?;
        let mut before = store
            .snapshot()
            .map_err(|e| format!("step {index}: store snapshot: {e}"))?;
        before.normalize();
        let result = store.apply(&step.op);
        if let Err(error) = &result
            && error.starts_with("store: ")
        {
            return Err(format!("step {index}: store infrastructure: {error}"));
        }
        let mut after = store
            .snapshot()
            .map_err(|e| format!("step {index}: store snapshot: {e}"))?;
        after.normalize();
        let expected_error = step
            .divergence
            .as_ref()
            .map_or(&step.error, |d| &d.store_error);
        let expected_snapshot = step
            .divergence
            .as_ref()
            .map_or(&step.snapshot, |d| &d.store_snapshot);
        if let Some(divergence) = &step.divergence {
            divergence
                .store_snapshot
                .validate()
                .map_err(|e| format!("step {index}: {e}"))?;
            if !divergences.iter().any(|(name, _)| *name == divergence.name) {
                return Err(format!(
                    "step {index}: uncatalogued divergence {}",
                    divergence.name
                ));
            }
        }
        if result.as_ref().err() != expected_error.as_ref() {
            return Err(format!(
                "step {index}: error class differs: actual {:?}, expected {:?}",
                result.err(),
                expected_error
            ));
        }
        if expected_error.is_some() && before != after {
            return Err(format!("step {index}: failed operation changed state"));
        }
        if &after != expected_snapshot {
            return Err(format!("step {index}: snapshot differs"));
        }
    }
    Ok(())
}

pub(super) fn manifest_json(mut manifest: serde_json::Value) -> Result<String, serde_json::Error> {
    manifest.sort_all_objects();
    serde_json::to_string_pretty(&manifest)
}

fn sort_work_op(mut op: super::work::Op) -> super::work::Op {
    if let super::work::Op::ApplyDecision { decision, .. } = &mut op {
        decision.sort_all_objects();
    }
    op
}

pub(super) fn generate_work(root: &Path, oracle: &Path) -> Result<(), String> {
    use super::{
        op::{RelOracle, StoreAdapter},
        work::{Op, WorkOracle, WorkStore},
    };
    use proptest::{
        prelude::*,
        strategy::ValueTree,
        test_runner::{Config, RngAlgorithm, TestRng, TestRunner},
    };
    use serde_json::json;
    use std::time::Duration;
    // Excluded until their runtime prerequisites and projections are modeled.
    // Some supported operations also have named Rust/Lean divergences; do not
    // silently turn a mismatch into an oracle-backed transcript.
    const EXCLUDED: &[&str] = &[];
    let id = 1_u64..5;
    let op = prop_oneof![
        (id.clone(), id.clone()).prop_map(|(task_id, attempt_id)| Op::ReserveAttempt { task_id, attempt_id }),
        id.clone().prop_map(|id| Op::AuthorizeLaunch { id }),
        id.clone().prop_map(|id| Op::RecoverPreLaunch { id }),
        id.clone().prop_map(|id| Op::ReconcileAttempt { id }),
        id.clone().prop_map(|id| Op::RequestCancellation { id }),
        (id.clone(), id.clone()).prop_map(|(task_id, attempt_id)| Op::FenceOrphan { task_id, attempt_id }),
        (id.clone(), id.clone(), id.clone()).prop_map(|(task_id, attempt_id, handover_id)| Op::SealHandover { task_id, attempt_id, handover_id }),
        (id.clone(), id.clone(), any::<bool>()).prop_map(|(id, task_id, human)| Op::ApplyDecision {
            id, decision: if human { json!({"taskId":task_id.to_string(),"kind":{"kind":"reject","fields":{}},"producer":{"kind":"human","fields":{}},"payload":"0","createdAt":"0","result":{"kind":"failed","fields":{}}}) } else { json!({"taskId":task_id.to_string(),"kind":{"kind":"start","fields":{}},"producer":{"kind":"system","fields":{}},"payload":"7","createdAt":"10","result":{"kind":"running","fields":{}}}) }
        }),
        (id.clone(), id).prop_map(|(id, successor)| Op::GrantTakeover { id, successor }),
    ];
    let strategy = proptest::collection::vec(op, 3..10);
    let mut sequences = Vec::new();
    for index in 0..64_u64 {
        let mut seed = [0_u8; 32];
        seed[..8].copy_from_slice(&index.to_le_bytes());
        let mut runner = TestRunner::new_with_rng(
            Config::default(),
            TestRng::from_seed(RngAlgorithm::ChaCha, &seed),
        );
        let random_ops = strategy
            .new_tree(&mut runner)
            .map_err(|e| e.to_string())?
            .current();
        let (fixture, ops) = match index {
            0 => (
                Some("ready"),
                vec![Op::ReserveAttempt {
                    task_id: 1,
                    attempt_id: 3,
                }],
            ),
            1 => (
                Some("needs_decision"),
                vec![Op::ApplyDecision {
                    id: 3,
                    decision: json!({"taskId":"1","kind":{"kind":"reject","fields":{}},"producer":{"kind":"human","fields":{}},"payload":"0","createdAt":"0","result":{"kind":"failed","fields":{}}}),
                }],
            ),
            2 => (
                Some("authorized"),
                vec![Op::SealHandover {
                    task_id: 1,
                    attempt_id: 2,
                    handover_id: 3,
                }],
            ),
            3 => (
                Some("sealed"),
                vec![Op::GrantTakeover {
                    id: 3,
                    successor: 4,
                }],
            ),
            _ => (None, random_ops),
        };
        let seed = seed
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect::<String>();
        sequences.push((seed, fixture, ops));
    }
    let mut lines = String::new();
    for (seed, fixture, ops) in sequences {
        let mut store = WorkStore::from_fixture(fixture)?;
        let mut model =
            WorkOracle::new(oracle, Duration::from_secs(30))?.with_state(store.wire_state()?);
        let mut steps = Vec::new();
        for op in ops {
            let store_before = store.snapshot()?;
            let oracle_before = model.snapshot();
            let actual = store.apply(&op);
            if let Err(error) = &actual
                && error.starts_with("store: ")
            {
                return Err(format!("store infrastructure: {error}"));
            }
            let expected = model.apply(&op);
            let store_snapshot = store.snapshot()?;
            let oracle_snapshot = model.snapshot();
            if (actual.is_err() && store_snapshot != store_before)
                || (expected.is_err() && oracle_snapshot != oracle_before)
            {
                return Err(format!(
                    "work sequence {seed}: failed operation changed state"
                ));
            }
            let divergence = if actual.as_ref().err() != expected.as_ref().err()
                || store_snapshot != oracle_snapshot
            {
                let classes = (
                    actual.as_ref().err().map(String::as_str),
                    expected.as_ref().err().map(String::as_str),
                );
                let name = match (&op, classes) {
                    (Op::ReserveAttempt { .. }, (None, None)) => "reserve_ready_task",
                    (Op::SealHandover { .. }, (None, Some("missing"))) => "seal_new_handover",
                    (Op::GrantTakeover { .. }, (None, None)) => "takeover_starts_successor",
                    (Op::ApplyDecision { .. }, (None, Some(_))) => "human_decision_admission",
                    (Op::FenceOrphan { .. }, (None, Some("missing"))) => "orphan_task_ignored",
                    (Op::FenceOrphan { .. }, (Some("unmodeled"), Some("missing"))) => {
                        "orphan_missing_backend"
                    }
                    (Op::RequestCancellation { .. }, (Some("unmodeled"), None)) => {
                        "cancellation_missing_attempt"
                    }
                    (Op::AuthorizeLaunch { .. }, (Some("invalid"), Some("missing"))) => {
                        "authorize_missing_attempt"
                    }
                    (Op::RecoverPreLaunch { .. }, (Some("invalid"), Some("missing"))) => {
                        "recover_missing_attempt"
                    }
                    (Op::RecoverPreLaunch { .. }, (Some("invalid"), None)) => {
                        "repeated_recovery_token"
                    }
                    (Op::RequestCancellation { .. }, (Some("missing"), None)) => {
                        "cancellation_missing_attempt"
                    }
                    (Op::RequestCancellation { .. }, (Some("cancelled"), None)) => {
                        "repeated_cancellation"
                    }
                    (Op::ReconcileAttempt { .. }, (Some("unmodeled"), None)) => {
                        "uncredentialed_prestart_report"
                    }
                    (Op::ReconcileAttempt { .. }, (Some("conflict"), None)) => {
                        "authorized_prestart_report"
                    }
                    (Op::SealHandover { .. }, (Some("conflict"), Some("missing"))) => {
                        "authorized_handover_missing"
                    }
                    (Op::SealHandover { .. }, (Some("unmodeled"), Some("missing"))) => {
                        "handover_requires_report_lease"
                    }
                    (Op::ApplyDecision { decision, .. }, (Some("conflict"), None))
                        if decision
                            .pointer("/producer/kind")
                            .and_then(serde_json::Value::as_str)
                            == Some("human") =>
                    {
                        "human_decision_admission"
                    }
                    (Op::ApplyDecision { decision, .. }, (Some("invalid"), Some("missing")))
                        if decision
                            .pointer("/producer/kind")
                            .and_then(serde_json::Value::as_str)
                            == Some("system") =>
                    {
                        "system_decision_missing_task"
                    }
                    (Op::ApplyDecision { decision, .. }, (Some("invalid"), None))
                        if decision
                            .pointer("/producer/kind")
                            .and_then(serde_json::Value::as_str)
                            == Some("system") =>
                    {
                        "system_decision_requires_human_admission"
                    }
                    _ => {
                        return Err(format!(
                            "work sequence {seed}: uncatalogued divergence: {op:?}, {classes:?}, snapshots equal: {}",
                            store_snapshot == oracle_snapshot
                        ));
                    }
                };
                Some(Divergence {
                    name: name.into(),
                    store_error: actual.err(),
                    store_snapshot: store_snapshot.clone(),
                })
            } else {
                None
            };
            let states_diverged = store_snapshot != oracle_snapshot;
            let op = sort_work_op(op);
            steps.push(super::transcript::Step {
                op,
                error: expected.err(),
                snapshot: oracle_snapshot,
                divergence,
            });
            if states_diverged {
                break;
            }
        }
        let transcript = super::transcript::Transcript {
            seed,
            starting_fixture: fixture.map(str::to_owned),
            steps,
        };
        lines.push_str(&serde_json::to_string(&transcript).map_err(|e| e.to_string())?);
        lines.push('\n');
    }
    let directory = root.join("testdata/formal/storediff");
    std::fs::create_dir_all(&directory).map_err(|e| e.to_string())?;
    let manifest = json!({"store":"work", "sequences":64, "sha256":crate::manifest::sha256(lines.as_bytes()), "coverage":"all nine operations with seeded sequences and catalogued divergences", "excludedOps": EXCLUDED, "seedAlgorithm": "ChaCha"});
    std::fs::write(directory.join("work.jsonl"), lines).map_err(|e| e.to_string())?;
    std::fs::write(
        directory.join("work.manifest.json"),
        format!("{}\n", manifest_json(manifest).map_err(|e| e.to_string())?),
    )
    .map_err(|e| e.to_string())?;
    Ok(())
}

#[cfg(test)]
mod ordering_tests {
    use super::super::work::Op;
    use super::sort_work_op;

    #[test]
    fn capture_manifest_json_sorts_nested_keys() {
        let manifest = serde_json::json!({"z": {"z": 2, "a": 1}, "a": 0});
        assert_eq!(
            super::manifest_json(manifest).unwrap(),
            "{\n  \"a\": 0,\n  \"z\": {\n    \"a\": 1,\n    \"z\": 2\n  }\n}"
        );
    }

    #[test]
    fn work_op_preserves_typed_order_and_sorts_embedded_decision() {
        let decision = serde_json::json!({"z": {"z": 2, "a": 1}, "a": 0});
        let op = sort_work_op(Op::ApplyDecision { id: 1, decision });
        assert_eq!(
            serde_json::to_string(&op).unwrap(),
            r#"{"op":"apply_decision","id":1,"decision":{"a":0,"z":{"a":1,"z":2}}}"#
        );
    }
}
