use noko_orchestrator::{
    caps::{LaunchDigest, WorkflowOrigin},
    db,
    host::BotHostLease,
    inbox::Inbox,
    state::{
        DroneRecord, DroneState, DroneStore, EscalationKind, EscalationRecord, EscalationStatus,
        Placement,
    },
};
use std::{
    io::{BufRead, BufReader},
    process::{Command, Stdio},
    sync::Arc,
    time::{Duration, Instant},
};

#[test]
fn send_jsonl_reports_pending_escalation() {
    let home = tempfile::Builder::new()
        .prefix("nk-")
        .tempdir_in("/tmp")
        .unwrap();
    let root = home.path().canonicalize().unwrap();
    let app = root.join(".noko/nokoapp");
    let guard = BotHostLease::try_acquire(&app).unwrap().unwrap();
    let clock = Arc::new(noko_clock::SystemClock);
    let path = app.join("bot/orchestrator.sqlite");
    let inbox = Inbox::new(db::open(&path, clock.as_ref()).unwrap(), clock.clone()).unwrap();
    let store = DroneStore::new(
        db::open(&path, clock.as_ref()).unwrap(),
        clock,
        noko_redact::Redactor::new(),
    );
    let id = "018f0000-0000-7000-8000-000000000001".parse().unwrap();
    store
        .create(&DroneRecord {
            id,
            topic: "topic:general".parse().unwrap(),
            attempt: 1_u64.try_into().unwrap(),
            state: DroneState::WaitingUser,
            placement: Placement::Local,
            origin: WorkflowOrigin::Registered,
            launch_digest: LaunchDigest("0".repeat(64)),
            output_ref: None,
            followups: vec![],
            worktree: None,
            created_at: "2026-01-01T00:00:00Z".into(),
            updated_at: "2026-01-01T00:00:00Z".into(),
        })
        .unwrap();
    store
        .create_escalation(&EscalationRecord {
            drone: id,
            attempt: 1_u64.try_into().unwrap(),
            request_id: "question-1".parse().unwrap(),
            kind: EscalationKind::Question {
                prompt: "choose".into(),
                options: vec!["yes".into()],
            },
            status: EscalationStatus::Pending,
        })
        .unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["send", "inspect", "--output", "jsonl"])
        .env_clear()
        .env("HOME", &root)
        .env("PATH", "/usr/bin:/bin")
        .current_dir(&root)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(30);
    let entry = loop {
        if let Some(entry) = inbox.claim_next(guard.host_id()).unwrap() {
            break entry;
        }
        assert!(
            child.try_wait().unwrap().is_none(),
            "send exited before submission"
        );
        assert!(Instant::now() < deadline, "send did not submit");
        std::thread::sleep(Duration::from_millis(25));
    };
    inbox
        .complete(
            entry.id,
            guard.host_id(),
            &serde_json::json!({"drone_id":id}),
        )
        .unwrap();
    let stdout = child.stdout.take().unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    let reader = std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines() {
            let _ = tx.send(line.unwrap());
        }
    });
    let escalation = loop {
        match rx.recv_timeout(Duration::from_secs(30)) {
            Ok(line) => {
                let frame: serde_json::Value = serde_json::from_str(&line).unwrap();
                if frame["type"] == "escalation" {
                    break frame;
                }
            }
            Err(error) => {
                child.kill().unwrap();
                child.wait().unwrap();
                reader.join().unwrap();
                panic!("missing escalation frame: {error}");
            }
        }
    };
    assert_eq!(escalation["drone_id"], id.to_string());
    assert_eq!(escalation["request_id"], "question-1");
    let clock = noko_clock::SystemClock;
    let db = db::open(&path, &clock).unwrap();
    let conn = db.connection();
    let text: String = conn
        .query_row(
            "SELECT record_json FROM drones WHERE id=?1",
            [id.to_string()],
            |row| row.get(0),
        )
        .unwrap();
    let mut record: serde_json::Value = serde_json::from_str(&text).unwrap();
    record["state"] = "Completed".into();
    conn.execute(
        "UPDATE drones SET record_json=?1 WHERE id=?2",
        [record.to_string(), id.to_string()],
    )
    .unwrap();
    let output = child.wait_with_output().unwrap();
    reader.join().unwrap();
    assert!(output.status.success(), "{output:?}");
}
