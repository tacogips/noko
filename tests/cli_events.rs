use std::{
    collections::BTreeSet,
    path::{Path, PathBuf},
    process::{Command, Output},
};

use noko::cli::inventory::cli_inventory;
use tempfile::TempDir;

fn run(home: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .env_clear()
        .env("HOME", home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .current_dir(home)
        .args(args)
        .output()
        .expect("run noko")
}

fn success(output: &Output) {
    assert!(
        output.status.success(),
        "status: {}; stdout: {}; stderr: {}",
        output.status,
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn events_paths_match_catalog() {
    let home = TempDir::new().unwrap();
    let prefix = "noko events ";
    let entries: Vec<_> = cli_inventory()
        .into_iter()
        .filter(|(path, _)| path.starts_with(prefix))
        .collect();
    let actual: BTreeSet<_> = entries
        .iter()
        .map(|(path, _)| path.strip_prefix(prefix).unwrap())
        .collect();
    let expected = [
        "validate",
        "emit",
        "list",
        "replay",
        "serve",
        "replies",
        "schedules list",
        "schedules inspect",
        "schedules cancel",
    ];
    assert_eq!(actual, expected.into_iter().collect());
    for (path, options) in entries {
        let mut args: Vec<_> = path.split_whitespace().skip(1).collect();
        args.push("--help");
        let output = run(home.path(), &args);
        success(&output);
        let help = String::from_utf8(output.stdout).unwrap();
        for option in options {
            assert!(help.contains(option), "{path} missing {option} in {help}");
        }
    }
}

struct Harness {
    _home: TempDir,
    path: PathBuf,
}

impl Harness {
    fn new(source: serde_json::Value) -> Self {
        Self::new_in(source, tempfile::tempdir().unwrap())
    }
    fn new_in(source: serde_json::Value, home: TempDir) -> Self {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(home.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let config = serde_json::json!({"sources": [source], "rules": []});
        std::fs::write(
            home.path().join("events.json"),
            serde_json::to_vec(&config).unwrap(),
        )
        .unwrap();
        let path = home.path().canonicalize().unwrap();
        Self { _home: home, path }
    }
    fn root(&self) -> &str {
        self.path.to_str().unwrap()
    }
    fn run(&self, args: &[&str]) -> Output {
        run(&self.path, args)
    }
    fn cron() -> Self {
        Self::new(serde_json::json!({"kind":"cron", "id":"timer", "schedule":"0 * * * * *"}))
    }
}

#[test]
fn events_schedules_list_json_uses_named_envelope() {
    let h = Harness::cron();
    let output = h.run(&[
        "events",
        "schedules",
        "list",
        "--event-root",
        h.root(),
        "--output",
        "json",
    ]);
    success(&output);
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["schedules"][0]["id"], "timer");
}

#[test]
fn events_validate_cli() {
    let h = Harness::cron();
    let output = h.run(&[
        "events",
        "validate",
        "--event-root",
        h.root(),
        "--output",
        "json",
    ]);
    success(&output);
    let json: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(json["diagnostics"], serde_json::json!([]));
}

#[test]
fn events_validate_rejects_chat_sdk_exit_1() {
    let h = Harness::new(serde_json::json!({"kind":"chat-sdk", "id":"chat"}));
    let output = h.run(&[
        "events",
        "validate",
        "--event-root",
        h.root(),
        "--output",
        "json",
    ]);
    assert_eq!(output.status.code(), Some(1));
    let json: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(json.to_string().contains("unsupported source kind"));
}

#[test]
fn events_schedules_cancel_pauses_cron_source() {
    let h = Harness::cron();
    let list = h.run(&[
        "events",
        "schedules",
        "list",
        "--event-root",
        h.root(),
        "--output",
        "json",
    ]);
    success(&list);
    assert!(String::from_utf8_lossy(&list.stdout).contains("timer"));
    let cancel = h.run(&[
        "events",
        "schedules",
        "cancel",
        "timer",
        "--event-root",
        h.root(),
        "--output",
        "json",
    ]);
    success(&cancel);
    let config: serde_json::Value =
        serde_json::from_slice(&std::fs::read(h.path.as_path().join("events.json")).unwrap())
            .unwrap();
    assert_eq!(config["sources"][0]["paused"], true);
    let missing = h.run(&[
        "events",
        "schedules",
        "cancel",
        "missing",
        "--event-root",
        h.root(),
        "--output",
        "json",
    ]);
    assert_eq!(missing.status.code(), Some(1));
}

#[test]
fn events_replay_read_only_cli() {
    use noko_events::{DispatchOutcome, EventEnvelope, EventReceipt, receipts::ReceiptLog};
    let h = Harness::cron();
    let log = ReceiptLog::open(h.path.as_path(), "receipts.jsonl").unwrap();
    log.append(&EventReceipt {
        receipt_id: "receipt-1".into(),
        event_id: "event-1".into(),
        envelope: EventEnvelope {
            source_id: "timer".into(),
            event_id: "event-1".into(),
            payload: serde_json::json!({"text":"hello"}),
            occurred_at: 0,
        },
        rule_id: "rule".into(),
        outcome: DispatchOutcome::Skipped {
            reason: "test".into(),
        },
    })
    .unwrap();
    let before = std::fs::read(h.path.as_path().join("receipts.jsonl")).unwrap();
    let output = h.run(&[
        "events",
        "replay",
        "receipt-1",
        "--event-root",
        h.root(),
        "--read-only",
        "--output",
        "json",
    ]);
    success(&output);
    assert!(String::from_utf8_lossy(&output.stdout).contains("receipt-1"));
    assert_eq!(
        std::fs::read(h.path.as_path().join("receipts.jsonl")).unwrap(),
        before
    );
    assert!(!h.path.as_path().join("sessions").exists());
}

#[test]
fn events_list_filters_status_and_limit() {
    use noko_events::{DispatchOutcome, EventEnvelope, EventReceipt, receipts::ReceiptLog};
    let h = Harness::cron();
    let log = ReceiptLog::open(h.path.as_path(), "receipts.jsonl").unwrap();
    for (id, outcome) in [
        (
            "one",
            DispatchOutcome::Skipped {
                reason: "test".into(),
            },
        ),
        (
            "two",
            DispatchOutcome::Failed {
                reason: "test".into(),
            },
        ),
        (
            "three",
            DispatchOutcome::Failed {
                reason: "test".into(),
            },
        ),
    ] {
        log.append(&EventReceipt {
            receipt_id: id.into(),
            event_id: id.into(),
            envelope: EventEnvelope {
                source_id: "timer".into(),
                event_id: id.into(),
                payload: serde_json::json!({}),
                occurred_at: 0,
            },
            rule_id: "rule".into(),
            outcome,
        })
        .unwrap();
    }
    let output = h.run(&[
        "events",
        "list",
        "--event-root",
        h.root(),
        "--status",
        "failed",
        "--limit",
        "1",
        "--output",
        "json",
    ]);
    success(&output);
    let rows: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let rows = rows["events"].as_array().unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["outcome"]["kind"], "failed");
    let invalid_status = h.run(&[
        "events",
        "list",
        "--event-root",
        h.root(),
        "--status",
        "unknown",
    ]);
    assert_eq!(invalid_status.status.code(), Some(2));
    for invalid in ["0", "1001"] {
        assert!(
            !h.run(&[
                "events",
                "list",
                "--event-root",
                h.root(),
                "--limit",
                invalid
            ])
            .status
            .success()
        );
    }
}

impl Harness {
    fn with_rule() -> Self {
        Self::with_rule_in(tempfile::tempdir().unwrap())
    }
    fn with_rule_in(home: TempDir) -> Self {
        let h = Self::new_in(serde_json::json!({"kind":"webhook", "id":"source"}), home);
        let workflow = h.path.join("workflow");
        std::fs::create_dir(&workflow).unwrap();
        let definition = serde_json::json!({"id":"fixture", "nodes":[{"id":"one", "kind":"agent"}, {"id":"compose", "kind":"plugin", "pluginId":"noko/json-compose", "version":"1", "config":{"payload":{"ok":true}}}], "steps":[{"id":"one", "nodeId":"one"}, {"id":"compose", "nodeId":"compose"}], "transitions":[{"fromStepId":"one", "target":{"kind":"local", "toStepId":"compose"}}]});
        std::fs::write(workflow.join("workflow.json"), definition.to_string()).unwrap();
        std::fs::write(
            h.path.join("scenario.json"),
            serde_json::json!({"mode":"strict", "nodes":{"one":[{"output":{"value":1}}]}})
                .to_string(),
        )
        .unwrap();
        let config = serde_json::json!({"sources": [{"kind":"webhook", "id":"source"}], "rules": [{"id":"rule", "source":"source", "workflow":workflow, "input_template":{"text":"{{event.payload.text}}"}}]});
        std::fs::write(
            h.path.as_path().join("events.json"),
            serde_json::to_vec(&config).unwrap(),
        )
        .unwrap();
        std::fs::write(h.path.as_path().join("event.json"), serde_json::to_vec(&serde_json::json!({"source_id":"source", "event_id":"event-1", "occurred_at":0, "payload":{"text":"hello"}})).unwrap()).unwrap();
        h
    }
    fn emit(&self, dry: bool) -> Output {
        let event = self.path.join("event.json");
        let store = self.path.join("sessions");
        let scenario = self.path.join("scenario.json");
        let mut args = vec![
            "events",
            "emit",
            "source",
            "--event-root",
            self.root(),
            "--event-file",
            event.to_str().unwrap(),
            "--session-store",
            store.to_str().unwrap(),
            "--mock-scenario",
            scenario.to_str().unwrap(),
            "--output",
            "json",
        ];
        if dry {
            args.push("--dry-run");
        }
        self.run(&args)
    }
}

#[test]
fn events_emit_dry_run_writes_no_session() {
    let h = Harness::with_rule();
    let output = h.emit(true);
    success(&output);
    assert!(!h.path.as_path().join("sessions").exists());
    assert!(String::from_utf8_lossy(&output.stdout).contains("read-only"));
}

#[test]
fn events_emit_dispatches_mock_scenario() {
    let h = Harness::with_rule();
    let output = h.emit(false);
    success(&output);
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(
        result.to_string().contains("dispatched"),
        "{result}; stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(h.path.as_path().join("sessions").exists());
    let log = noko_events::receipts::ReceiptLog::open(h.path.as_path(), "receipts.jsonl").unwrap();
    assert_eq!(log.read_all().unwrap().len(), 1);
}

#[test]
fn events_emit_deduplicates_payload_event_id_across_processes() {
    let h = Harness::with_rule();
    std::fs::write(
        h.path.join("event.json"),
        serde_json::json!({"eventId":"event-1", "text":"hello"}).to_string(),
    )
    .unwrap();
    let first = h.emit(false);
    success(&first);
    let first: serde_json::Value = serde_json::from_slice(&first.stdout).unwrap();
    assert_eq!(first[0]["event_id"], "event-1");
    assert_eq!(first[0]["duplicate"], false);

    let second = h.emit(false);
    success(&second);
    let second: serde_json::Value = serde_json::from_slice(&second.stdout).unwrap();
    assert_eq!(second[0]["duplicate"], true);
    assert_eq!(second[0]["receipt_id"], first[0]["receipt_id"]);
    let log = noko_events::receipts::ReceiptLog::open(&h.path, "receipts.jsonl").unwrap();
    assert_eq!(log.read_all().unwrap().len(), 1);
}

fn serve_with_limit(mode: Option<&str>) {
    use std::{
        process::Stdio,
        time::{Duration, Instant},
    };
    let short_home = tempfile::Builder::new()
        .prefix("nk-fxa-")
        .tempdir_in("/private/tmp")
        .unwrap();
    let h = Harness::with_rule_in(short_home);
    let workflow = h.path.join("workflow");
    let config = serde_json::json!({"sources":[{"kind":"cron", "id":"timer", "schedule":"* * * * * *"}], "rules":[{"id":"rule", "source":"timer", "workflow":workflow, "input_template":{}}]});
    std::fs::write(
        h.path.join("events.json"),
        serde_json::to_vec(&config).unwrap(),
    )
    .unwrap();
    let scenario = h.path.join("scenario.json");
    let store = h.path.as_path().join("sessions");
    let mut command = Command::new(env!("CARGO_BIN_EXE_noko"));
    command
        .env_clear()
        .env("HOME", h.root())
        .current_dir(h.root())
        .args([
            "events",
            "serve",
            "--event-root",
            h.root(),
            "--session-store",
            store.to_str().unwrap(),
            "--limit",
            "1",
            "--mock-scenario",
            scenario.to_str().unwrap(),
        ]);
    if let Some(mode) = mode {
        command.arg(mode);
    }
    let mut child = command
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        if child.try_wait().unwrap().is_some() {
            break;
        }
        if Instant::now() >= deadline {
            child.kill().unwrap();
            let output = child.wait_with_output().unwrap();
            panic!(
                "serve timed out: {}",
                String::from_utf8_lossy(&output.stderr)
            );
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let output = child.wait_with_output().unwrap();
    success(&output);
    if mode.is_some() {
        assert!(!h.path.as_path().join("receipts.jsonl").exists());
        assert!(!h.path.as_path().join("cursors").exists());
        assert!(!store.exists());
        assert!(
            !h.path
                .join(".noko/nokoapp/sessions/runtime-message-log.sqlite")
                .exists()
        );
    } else {
        let log =
            noko_events::receipts::ReceiptLog::open(h.path.as_path(), "receipts.jsonl").unwrap();
        let receipts = log.read_all().unwrap();
        assert_eq!(receipts.len(), 1);
        assert!(
            matches!(
                receipts[0].outcome,
                noko_events::DispatchOutcome::Dispatched { .. }
            ),
            "{:?}",
            receipts[0].outcome
        );
        assert!(store.exists());
    }
}

#[test]
fn events_serve_read_only_persists_nothing() {
    serve_with_limit(Some("--read-only"));
}

#[test]
fn events_serve_dry_run_limit_stops() {
    serve_with_limit(Some("--dry-run"));
}

#[test]
fn events_serve_limit_stops_and_exits_0() {
    serve_with_limit(None);
}

#[test]
fn events_replies_lists_inbound_receipts() {
    let h = Harness::with_rule();
    let emitted = h.emit(false);
    success(&emitted);
    let emitted: serde_json::Value = serde_json::from_slice(&emitted.stdout).unwrap();
    let store = h.path.join("sessions");
    let output = h.run(&[
        "events",
        "replies",
        "--event-root",
        h.root(),
        "--session-store",
        store.to_str().unwrap(),
        "--limit",
        "1",
        "--output",
        "json",
    ]);
    success(&output);
    let rows: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let rows = rows["replies"].as_array().unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["receipt"], emitted[0]["receipt_id"]);
    assert!(rows[0]["session_id"].as_str().is_some());
}

#[test]
fn events_replay_emitted_receipt_creates_distinct_inbound_receipt() {
    let h = Harness::with_rule();
    let emitted = h.emit(false);
    success(&emitted);
    let emitted: serde_json::Value = serde_json::from_slice(&emitted.stdout).unwrap();
    assert!(
        emitted[0]["outcome"].to_string().contains("dispatched"),
        "{emitted}"
    );
    let original = emitted[0]["receipt_id"].as_str().unwrap();
    let store = h.path.join("sessions");
    let scenario = h.path.join("scenario.json");
    let replay = h.run(&[
        "events",
        "replay",
        original,
        "--event-root",
        h.root(),
        "--session-store",
        store.to_str().unwrap(),
        "--mock-scenario",
        scenario.to_str().unwrap(),
        "--output",
        "json",
    ]);
    success(&replay);
    let replay: serde_json::Value = serde_json::from_slice(&replay.stdout).unwrap();
    assert!(
        !replay.to_string().contains("INBOUND_RECEIPT_DUPLICATE"),
        "{replay}"
    );
    assert!(
        replay["outcome"].to_string().contains("dispatched"),
        "{replay}"
    );
    let new_id = replay["receipt_id"].as_str().unwrap();
    assert_ne!(new_id, original);
    let replies = h.run(&[
        "events",
        "replies",
        "--session-store",
        store.to_str().unwrap(),
        "--output",
        "json",
    ]);
    success(&replies);
    let replies: serde_json::Value = serde_json::from_slice(&replies.stdout).unwrap();
    assert!(
        replies["replies"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["receipt"] == new_id),
        "{replies}"
    );
    let log = noko_events::receipts::ReceiptLog::open(&h.path, "receipts.jsonl").unwrap();
    let receipts = log.read_all().unwrap();
    assert_eq!(receipts.len(), 2);
    assert_eq!(receipts[1].receipt_id, new_id);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn events_replay_redispatches_without_reply_authority() {
    use noko_events::{DispatchOutcome, EventEnvelope, EventReceipt, receipts::ReceiptLog};
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/bot123:synthetic-token/sendMessage"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"ok":true})))
        .expect(0)
        .mount(&server)
        .await;
    let h = Harness::with_rule();
    let workflow = h.path.as_path().join("reply-workflow");
    std::fs::create_dir(&workflow).unwrap();
    std::fs::write(workflow.join("workflow.json"), serde_json::json!({"id":"reply", "nodes":[{"id":"n", "kind":"plugin", "pluginId":"noko/chat-reply-worker", "version":"1", "config":{"textTemplate":"hello"}}], "steps":[{"id":"s", "nodeId":"n"}]}).to_string()).unwrap();
    let config = serde_json::json!({"sources":[{"kind":"telegram", "id":"source", "base_url":server.uri(), "token_env":"CHAT_TOKEN", "cursor_path":"cursor"}], "rules":[{"id":"rule", "source":"source", "workflow":workflow, "input_template":{}}]});
    std::fs::write(h.path.as_path().join("events.json"), config.to_string()).unwrap();
    let log = ReceiptLog::open(h.path.as_path(), "receipts.jsonl").unwrap();
    log.append(&EventReceipt {receipt_id:"first".into(), event_id:"event-1".into(), envelope:EventEnvelope {source_id:"source".into(), event_id:"event-1".into(), payload:serde_json::json!({"platform":"telegram", "channel":"123", "message_id":"456", "text":"hello", "reply":{"destination":"room", "capability":"synthetic"}}), occurred_at:0}, rule_id:"rule".into(), outcome:DispatchOutcome::Skipped {reason:"test".into()}}).unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env_clear()
        .env("HOME", h.root())
        .env("CHAT_TOKEN", "123:synthetic-token")
        .current_dir(h.root())
        .args([
            "events",
            "replay",
            "first",
            "--event-root",
            h.root(),
            "--output",
            "json",
        ])
        .output()
        .unwrap();
    success(&output);
    let receipts = log.read_all().unwrap();
    assert_eq!(receipts.len(), 2);
    assert_ne!(receipts[0].receipt_id, receipts[1].receipt_id);
    assert_eq!(receipts[1].envelope, receipts[0].envelope);
    assert!(
        matches!(&receipts[1].outcome, DispatchOutcome::Failed { reason } if reason == "EXECUTION_FAILED: Workflow execution failed"),
        "reply worker must fail without inbound reply authority: {:?}",
        receipts[1].outcome
    );
    server.verify().await;
}

#[test]
fn events_rejects_inbound_persona_router_without_operator_grant() {
    let h = Harness::with_rule();
    let workflow = h.path.join("workflow");
    std::fs::write(workflow.join("workflow.json"), serde_json::json!({
        "id":"fixture", "nodes":[{"id":"router", "kind":"plugin", "pluginId":"noko/chat-persona-router", "version":"1"}],
        "steps":[{"id":"router", "nodeId":"router"}]
    }).to_string()).unwrap();
    // Event data cannot provide the operator-controlled router authority.
    std::fs::write(
        h.path.join("event.json"),
        serde_json::json!({
            "source_id":"source", "event_id":"event-1", "occurred_at":0,
            "payload":{"text":"hello alpha", "persona_router":{
                "binding":"rule", "workflow":"fixture", "caller":"local:owner",
                "tenant":"source", "scope":"rule", "personas":["alpha"]
            }}
        })
        .to_string(),
    )
    .unwrap();
    let output = h.emit(false);
    success(&output);
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result[0]["outcome"]["kind"], "failed", "{result}");
    assert_eq!(
        result[0]["outcome"]["reason"],
        "PERSONA_ROUTER_UNAVAILABLE: no trusted persona-router grant for binding rule",
        "{result}"
    );
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&h.path.join("sessions")).unwrap(),
    );
    assert!(store.list_inbound_receipts(10).unwrap().is_empty());
}

#[test]
fn events_replay_rejects_persona_router_without_operator_grant() {
    let h = Harness::with_rule();
    std::fs::write(h.path.join("workflow/workflow.json"), serde_json::json!({
        "id":"fixture", "nodes":[{"id":"router", "kind":"plugin", "pluginId":"noko/chat-persona-router", "version":"1"}],
        "steps":[{"id":"router", "nodeId":"router"}]
    }).to_string()).unwrap();
    let emitted = h.emit(true);
    success(&emitted);
    let emitted: serde_json::Value = serde_json::from_slice(&emitted.stdout).unwrap();
    let receipt = emitted[0]["receipt_id"].as_str().unwrap();
    let output = h.run(&[
        "events",
        "replay",
        receipt,
        "--event-root",
        h.root(),
        "--output",
        "json",
    ]);
    success(&output);
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["outcome"]["kind"], "failed", "{result}");
    assert_eq!(
        result["outcome"]["reason"],
        "PERSONA_ROUTER_UNAVAILABLE: no trusted persona-router grant for binding rule",
        "{result}"
    );
}

#[cfg(unix)]
#[test]
fn events_emit_rejects_duplicate_persona_grants_at_config_load() {
    use std::os::unix::fs::PermissionsExt;
    let h = Harness::with_rule();
    let dir = h.path.join(".noko");
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("config.toml");
    let entry = "[[events.persona_router]]\nbinding='rule'\nworkflow='fixture'\ncaller='local:owner'\ntenant='source'\nscope='rule'\npersonas=['alpha']\n";
    std::fs::write(&path, format!("{entry}\n{entry}")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let output = h.emit(false);
    assert_eq!(output.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&output.stderr).contains("INVALID_CONFIG"));
    assert!(!h.path.join("receipts.jsonl").exists());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn events_serve_chat_replies_to_exact_inbound_receipt() {
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{body_json, method, path, query_param},
    };
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/bot123:synthetic-token/getUpdates"))
        .and(query_param("offset", "-1"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(serde_json::json!({"ok":true,"result":[]})),
        )
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/bot123:synthetic-token/getUpdates"))
        .and(query_param("offset", "0"))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"ok":true,"result":[{"update_id":1,"message":{"message_id":456,"chat":{"id":123},"from":{"id":7},"text":"hello"}}]})))
        .mount(&server).await;
    Mock::given(method("POST"))
        .and(path("/bot123:synthetic-token/sendMessage"))
        .and(body_json(
            serde_json::json!({"chat_id":"123","reply_to_message_id":456,"text":"Synthetic reply"}),
        ))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"ok":true})))
        .expect(1)
        .mount(&server)
        .await;
    let short_home = tempfile::Builder::new()
        .prefix("nk-fxa-")
        .tempdir_in("/private/tmp")
        .unwrap();
    let h = Harness::with_rule_in(short_home);
    let workflow = h.path.join("workflow");
    std::fs::write(workflow.join("workflow.json"), serde_json::json!({
        "id":"fixture", "nodes":[{"id":"reply", "kind":"plugin", "pluginId":"noko/chat-reply-worker", "version":"1", "config":{"textTemplate":"Synthetic reply"}}],
        "steps":[{"id":"reply", "nodeId":"reply"}]
    }).to_string()).unwrap();
    std::fs::write(h.path.join("events.json"), serde_json::json!({
        "sources":[{"kind":"telegram", "id":"source", "base_url":server.uri(), "token_env":"CHAT_TOKEN", "cursor_path":"cursor"}],
        "rules":[{"id":"rule", "source":"source", "workflow":workflow, "input_template":{}}]
    }).to_string()).unwrap();
    let store = h.path.join("sessions");
    let env_file = h.path.join("environment.json");
    std::fs::write(&env_file, r#"{"CHAT_TOKEN":"123:synthetic-token"}"#).unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env_clear()
        .env("HOME", h.root())
        .env("NOKO_STATE_DIR", h.path.join("state"))
        .current_dir(h.root())
        .args([
            "events",
            "serve",
            "--event-root",
            h.root(),
            "--session-store",
            store.to_str().unwrap(),
            "--limit",
            "1",
            "--runtime-environment-file",
            env_file.to_str().unwrap(),
        ])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
    loop {
        if child.try_wait().unwrap().is_some() {
            break;
        }
        if std::time::Instant::now() >= deadline {
            child.kill().unwrap();
            let output = child.wait_with_output().unwrap();
            panic!(
                "chat serve timed out: {}; requests: {:?}",
                String::from_utf8_lossy(&output.stderr),
                server.received_requests().await
            );
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    let output = child.wait_with_output().unwrap();
    success(&output);
    let log = noko_events::receipts::ReceiptLog::open(&h.path, "receipts.jsonl").unwrap();
    let receipts = log.read_all().unwrap();
    assert_eq!(receipts.len(), 1);
    assert!(
        matches!(
            receipts[0].outcome,
            noko_events::DispatchOutcome::Dispatched { .. }
        ),
        "{:?}; requests: {:?}; stderr: {}",
        receipts[0].outcome,
        server.received_requests().await,
        String::from_utf8_lossy(&output.stderr)
    );
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&store).unwrap(),
    );
    let inbound = store.list_inbound_receipts(10).unwrap();
    assert_eq!(inbound.len(), 1);
    assert_eq!(inbound[0].receipt, receipts[0].receipt_id);
    assert!(inbound[0].delivered_at.is_some());
    server.verify().await;
}

#[test]
fn events_replay_after_dry_run_preserves_receipt_identity() {
    let h = Harness::with_rule();
    let emitted = h.emit(true);
    success(&emitted);
    let emitted: serde_json::Value = serde_json::from_slice(&emitted.stdout).unwrap();
    let original = emitted[0]["receipt_id"].as_str().unwrap();
    let store = h.path.join("sessions");
    let scenario = h.path.join("scenario.json");
    let replay = h.run(&[
        "events",
        "replay",
        original,
        "--event-root",
        h.root(),
        "--session-store",
        store.to_str().unwrap(),
        "--mock-scenario",
        scenario.to_str().unwrap(),
        "--output",
        "json",
    ]);
    success(&replay);
    let replay: serde_json::Value = serde_json::from_slice(&replay.stdout).unwrap();
    assert_eq!(replay["replayed"], true);
    assert_eq!(replay["original_receipt_id"], original);
    assert_eq!(replay["outcome"]["kind"], "dispatched", "{replay}");
    let id = replay["receipt_id"].as_str().unwrap();
    assert_ne!(id, original);
    let log = noko_events::receipts::ReceiptLog::open(&h.path, "receipts.jsonl").unwrap();
    let receipts = log.read_all().unwrap();
    assert_eq!(receipts[1].receipt_id, id);
    let replies = h.run(&[
        "events",
        "replies",
        "--session-store",
        store.to_str().unwrap(),
        "--output",
        "json",
    ]);
    success(&replies);
    let replies: serde_json::Value = serde_json::from_slice(&replies.stdout).unwrap();
    assert!(
        replies["replies"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["receipt"] == id)
    );
}
