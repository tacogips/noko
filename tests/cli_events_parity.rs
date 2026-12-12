#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use serde_json::Value;
use std::path::Path;

#[test]
fn parity_fixture_replay_after_dry_run_dispatches_and_preserves_receipt() {
    let env = IsolatedNokoEnv::new();
    let root = env.root();
    let fixtures = Path::new(env!("CARGO_MANIFEST_DIR")).join("testdata/parity/fixtures/events");
    for file in [
        "payload.json",
        "noko-event-root/events.json",
        "noko-event-root/sources/parity-webhook.json",
        "noko-event-root/bindings/parity-binding.json",
        "noko/synthetic-worker/workflow.json",
        "noko/synthetic-worker/nodes/node-main-worker.json",
        "noko/synthetic-worker/mock-scenario.json",
    ] {
        let destination = match file.strip_prefix("noko-event-root/") {
            Some(relative) => env.event_root().join(relative),
            None => root.join(file),
        };
        std::fs::create_dir_all(destination.parent().unwrap()).unwrap();
        std::fs::copy(fixtures.join(file), destination).unwrap();
    }
    let event_root = env.event_root();
    let definitions = root.join("noko");
    let scenario = definitions.join("synthetic-worker/mock-scenario.json");
    env.register_workflow_path(&definitions.join("synthetic-worker"));
    let run = |action: &str, identity: &str, dry_run: bool| {
        let mut command = env.command();
        command
            .args(["events", action, identity])
            .arg("--mock-scenario")
            .arg(&scenario)
            .args(["--output", "json"]);
        if dry_run {
            command
                .arg("--event-file")
                .arg(root.join("payload.json"))
                .arg("--dry-run");
        }
        let output = command.output().unwrap();
        assert!(
            output.status.success(),
            "stdout: {} stderr: {}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };
    let emitted = run("emit", "parity-webhook", true);
    let original = emitted[0]["receipt_id"].as_str().unwrap();
    let replay = run("replay", original, false);
    assert_eq!(replay["replayed"], true);
    assert_eq!(replay["original_receipt_id"], original);
    assert_eq!(replay["outcome"]["kind"], "dispatched", "{replay}");
    let receipt = replay["receipt_id"].as_str().unwrap();
    assert_ne!(receipt, original);
    let log = noko_events::receipts::ReceiptLog::open(event_root, "receipts.jsonl").unwrap();
    let stored = log.read_all().unwrap();
    assert_eq!(stored.last().unwrap().receipt_id, receipt);
}
