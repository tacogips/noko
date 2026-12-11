use std::path::PathBuf;

#[test]
fn task_mutations_match_live_oracle() {
    let config = noko_formal_harness::config::HarnessConfig::from_pairs(
        std::env::vars().filter(|(key, _)| key.starts_with("NOKO_FORMAL_")),
    )
    .unwrap();
    if !config.live {
        return;
    }
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let oracle = if config.oracle_bin.is_relative() {
        root.join(config.oracle_bin)
    } else {
        config.oracle_bin
    };
    noko_formal_harness::storediff::specialist::compare_task_operations(&oracle).unwrap();
}

#[test]
fn lease_fences_match_live_oracle() {
    let config = noko_formal_harness::config::HarnessConfig::from_pairs(
        std::env::vars().filter(|(key, _)| key.starts_with("NOKO_FORMAL_")),
    )
    .unwrap();
    if !config.live {
        return;
    }
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let oracle = if config.oracle_bin.is_relative() {
        root.join(config.oracle_bin)
    } else {
        config.oracle_bin
    };
    noko_formal_harness::storediff::specialist::compare_lease_operations(&oracle).unwrap();
}

#[test]
fn delivery_fences_match_live_oracle() {
    let config = noko_formal_harness::config::HarnessConfig::from_pairs(
        std::env::vars().filter(|(key, _)| key.starts_with("NOKO_FORMAL_")),
    )
    .unwrap();
    if !config.live {
        return;
    }
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let oracle = if config.oracle_bin.is_relative() {
        root.join(config.oracle_bin)
    } else {
        config.oracle_bin
    };
    noko_formal_harness::storediff::specialist::compare_delivery_operations(&oracle).unwrap();
}

#[test]
fn launch_and_reopen_match_live_oracle() {
    let config = noko_formal_harness::config::HarnessConfig::from_pairs(
        std::env::vars().filter(|(key, _)| key.starts_with("NOKO_FORMAL_")),
    )
    .unwrap();
    if !config.live {
        return;
    }
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let oracle = if config.oracle_bin.is_relative() {
        root.join(config.oracle_bin)
    } else {
        config.oracle_bin
    };
    noko_formal_harness::storediff::specialist::compare_launch_operations(&oracle).unwrap();
}

#[test]
fn lease_transcript_replays_without_oracle() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../testdata/formal/storediff");
    let data = std::fs::read_to_string(root.join("specialist.jsonl")).unwrap();
    let manifest: serde_json::Value =
        serde_json::from_slice(&std::fs::read(root.join("specialist.manifest.json")).unwrap())
            .unwrap();
    assert_eq!(
        manifest["sha256"],
        noko_formal_harness::manifest::sha256(data.as_bytes())
    );
    assert_eq!(data.lines().count(), 5);
    for line in data.lines() {
        let value: serde_json::Value = serde_json::from_str(line).unwrap();
        match value["seed"].as_str().unwrap() {
            "lease-1" => {
                let transcript: noko_formal_harness::storediff::transcript::Transcript<
                    noko_formal_harness::storediff::specialist::LeaseOp,
                > = serde_json::from_value(value).unwrap();
                let mut store =
                    noko_formal_harness::storediff::specialist::LeaseStore::new().unwrap();
                noko_formal_harness::storediff::transcript::replay(&transcript, &mut store, &[])
                    .unwrap();
            }
            "dispatch-1" | "dispatch-skip" => {
                let transcript: noko_formal_harness::storediff::transcript::Transcript<
                    noko_formal_harness::storediff::specialist::DispatchOp,
                > = serde_json::from_value(value).unwrap();
                let mut store =
                    noko_formal_harness::storediff::specialist::DispatchStore::new().unwrap();
                noko_formal_harness::storediff::transcript::replay(
                    &transcript,
                    &mut store,
                    noko_formal_harness::storediff::specialist::SPECIALIST_DIVERGENCES,
                )
                .unwrap();
            }
            "delivery-1" => {
                let transcript: noko_formal_harness::storediff::transcript::Transcript<
                    noko_formal_harness::storediff::specialist::DeliveryOp,
                > = serde_json::from_value(value).unwrap();
                let mut store =
                    noko_formal_harness::storediff::specialist::DeliveryStore::new().unwrap();
                noko_formal_harness::storediff::transcript::replay(
                    &transcript,
                    &mut store,
                    noko_formal_harness::storediff::specialist::SPECIALIST_DIVERGENCES,
                )
                .unwrap();
            }
            "task-1" => {
                let transcript: noko_formal_harness::storediff::transcript::Transcript<
                    noko_formal_harness::storediff::specialist::TaskOp,
                > = serde_json::from_value(value).unwrap();
                let mut store =
                    noko_formal_harness::storediff::specialist::TaskStore::new().unwrap();
                noko_formal_harness::storediff::transcript::replay(&transcript, &mut store, &[])
                    .unwrap();
            }
            seed => panic!("unexpected seed {seed}"),
        }
    }
}
