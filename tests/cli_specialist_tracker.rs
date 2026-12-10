#![cfg(unix)]

use noko_specialist::store::SqliteSpecialistStore;
use noko_store_sqlite::SqliteStore;
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    process::{Command, Output},
};

struct Fixture {
    _temp: tempfile::TempDir,
    home: PathBuf,
    bin: PathBuf,
    state: PathBuf,
}
impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let bin = home.join("bin");
        let state = home.join("state");
        for path in [&bin, &state, &home.join(".noko")] {
            fs::create_dir(path).unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let config = home.join(".noko/config.toml");
        fs::write(
            &config,
            format!(
                "[plugin]\nbinary_directory = {}\n",
                toml::Value::String(bin.to_string_lossy().into_owned())
            ),
        )
        .unwrap();
        fs::set_permissions(config, fs::Permissions::from_mode(0o600)).unwrap();
        fs::write(home.join("transport.json"), r#"{"wrike":{"folderId":"folder-test","statusByLifecycle":{"active":"status-active","succeeded":"status-done"}}}"#).unwrap();
        let f = Self {
            _temp: temp,
            home,
            bin,
            state,
        };
        f.with_store(|store| {
            store.init_schema().unwrap();
        });
        f
    }
    fn with_store<T>(&self, f: impl FnOnce(&SqliteSpecialistStore<'_>) -> T) -> T {
        let db = SqliteStore::from_database(noko_store_sqlite::schema::open(&self.state).unwrap());
        f(&SqliteSpecialistStore::new(&db))
    }
    fn script(&self, name: &str, body: &str) {
        let path = self.bin.join(name);
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    fn enqueue(&self, operation: &str) {
        let payload =
            serde_json::json!({"state":"succeeded", "detail":"x".repeat(300)}).to_string();
        self.with_store(|s| s.immediate(|tx| {
            tx.connection().execute("INSERT INTO specialist_outbox(task_id,destination,payload,created_at,operation) VALUES('task-test','tracker',?1,'2026-01-01T00:00:00Z',?2)", [payload.as_str(), operation])?;
            Ok(())
        }).unwrap());
    }
    fn mapping(&self, remote: &str) {
        self.with_store(|s| s.map_tracker_task("task-test", remote).unwrap());
    }
    fn state(&self) -> (String, Option<String>) {
        self.with_store(|s| s.immediate(|tx| Ok(tx.connection().query_row("SELECT state,remote_receipt_id FROM specialist_outbox ORDER BY seq DESC LIMIT 1", [], |r| Ok((r.get(0)?,r.get(1)?)))?)).unwrap())
    }
    fn run(&self, extra: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .env("HOME", &self.home)
            .env("NOKO_SPECIALIST_TEST_RUNNER", "1")
            .env("SPECIALIST_TEST_SECRET", "invented-value")
            .env("WRIKE_GATEWAY_API_BASE_URL", "https://example.invalid")
            .current_dir(&self.home)
            .args([
                "specialist",
                "serve",
                "--once",
                "--state-root",
                "state",
                "--transport-config",
                "transport.json",
            ])
            .args(extra)
            .output()
            .unwrap()
    }
    fn serve(&self) {
        let output = self.run(&[]);
        assert!(output.status.success(), "{output:?}");
    }
    fn args(&self, name: &str) -> Vec<String> {
        fs::read_to_string(self.home.join(name))
            .unwrap()
            .lines()
            .map(str::to_owned)
            .collect()
    }
}
fn assert_command(args: &[String], operation: &str) -> serde_json::Value {
    assert_eq!(&args[0..2], ["graphql", "query"]);
    assert!(args[2].contains(operation), "{}", args[2]);
    assert_eq!(args[3], "--variables");
    serde_json::from_str(&args[4]).unwrap()
}
fn script_output(log: &str, response: &str) -> String {
    format!("printf '%s\\n' \"$@\" > \"$HOME/{log}\"\nprintf '%s\\n' '{response}'")
}
#[test]
fn create_and_update_use_writer_and_persist_mapping() {
    let f = Fixture::new();
    f.script(
        "noko-wrike-writer",
        &script_output(
            "writer-args",
            r#"{"data":{"createTask":{"task":{"id":"remote-test"}}}}"#,
        ),
    );
    f.enqueue("ownership");
    f.serve();
    assert_eq!(f.state(), ("delivered".into(), Some("remote-test".into())));
    assert_eq!(
        f.with_store(|s| s.tracker_task("task-test").unwrap()),
        Some("remote-test".into())
    );
    let input = assert_command(&f.args("writer-args"), "createTask");
    assert_eq!(input["input"]["folderId"], "folder-test");
    assert_eq!(
        input["input"]["title"].as_str().unwrap().chars().count(),
        200
    );
    assert!(
        input["input"]["description"]
            .as_str()
            .unwrap()
            .contains("[riela-correlation:outbox-1]")
    );
    f.script(
        "noko-wrike-writer",
        &script_output(
            "writer-args",
            r#"{"data":{"updateTask":{"task":{"id":"remote-test"}}}}"#,
        ),
    );
    f.enqueue("lifecycle");
    f.serve();
    assert_eq!(f.state(), ("delivered".into(), Some("remote-test".into())));
    let input = assert_command(&f.args("writer-args"), "updateTask");
    assert_eq!(input["input"]["taskId"], "remote-test");
    assert_eq!(input["input"]["status"], "status-done");
    assert!(
        input["input"]["description"]
            .as_str()
            .unwrap()
            .contains("[riela-correlation:outbox-2]")
    );
}
fn reader(f: &Fixture, nodes: &str) {
    let response = format!(
        r#"{{"data":{{"tasks":{{"nodes":{nodes},"pageInfo":{{"nextPageToken":null}}}}}}}}"#
    );
    f.script(
        "noko-wrike-reader",
        &script_output("reader-args", &response),
    );
}
fn uncertain(f: &Fixture) {
    f.script(
        "noko-wrike-writer",
        "printf '%s\\n' called >> \"$HOME/writer-calls\"\nexit 1",
    );
    f.enqueue("ownership");
    f.serve();
    assert_eq!(f.state().0, "uncertain");
}
#[test]
fn uncertain_write_is_reconciled_using_reader_without_replacement() {
    let f = Fixture::new();
    uncertain(&f);
    reader(
        &f,
        r#"[{"id":"remote-test","description":"[riela-correlation:outbox-1]"}]"#,
    );
    f.serve();
    assert_eq!(f.state(), ("delivered".into(), Some("remote-test".into())));
    assert_eq!(
        f.with_store(|s| s.tracker_task("task-test").unwrap()),
        Some("remote-test".into())
    );
    assert_command(&f.args("reader-args"), "tasks");
    assert_eq!(
        fs::read_to_string(f.home.join("writer-calls"))
            .unwrap()
            .lines()
            .count(),
        1
    );
}
#[test]
fn not_found_remains_uncertain_without_replacement() {
    let f = Fixture::new();
    uncertain(&f);
    reader(&f, "[]");
    f.serve();
    f.serve();
    assert_eq!(f.state().0, "uncertain");
    assert_eq!(
        fs::read_to_string(f.home.join("writer-calls"))
            .unwrap()
            .lines()
            .count(),
        1
    );
}
#[test]
fn conflicting_mapping_remains_uncertain() {
    let f = Fixture::new();
    uncertain(&f);
    f.mapping("existing-test");
    reader(
        &f,
        r#"[{"id":"other-test","description":"[riela-correlation:outbox-1]"}]"#,
    );
    f.serve();
    assert_eq!(f.state().0, "uncertain");
    assert_eq!(
        f.with_store(|s| s.tracker_task("task-test").unwrap()),
        Some("existing-test".into())
    );
}
#[test]
fn missing_writer_is_permanent() {
    let f = Fixture::new();
    f.enqueue("ownership");
    f.serve();
    assert_eq!(f.state().0, "permanent_failure");
}
#[test]
fn mock_scenario_rejects_production_wrike_transport() {
    let f = Fixture::new();
    let output = f.run(&["--mock-scenario", "unused.json"]);
    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr)
            .contains("mock scenario cannot select the production Wrike transport"),
        "{output:?}"
    );
}
#[test]
fn lifecycle_without_mapping_is_uncertain_and_missing_status_is_permanent() {
    let f = Fixture::new();
    f.enqueue("lifecycle");
    f.serve();
    assert_eq!(f.state().0, "uncertain");
    let g = Fixture::new();
    g.mapping("remote-test");
    fs::write(
        g.home.join("transport.json"),
        r#"{"wrike":{"folderId":"folder-test","statusByLifecycle":{}}}"#,
    )
    .unwrap();
    g.enqueue("lifecycle");
    g.serve();
    assert_eq!(g.state().0, "permanent_failure");
}

#[test]
fn receipt_already_mapped_to_another_task_remains_uncertain() {
    let f = Fixture::new();
    uncertain(&f);
    f.with_store(|store| store.map_tracker_task("other-task", "remote-test").unwrap());
    reader(
        &f,
        r#"[{"id":"remote-test","description":"[riela-correlation:outbox-1]"}]"#,
    );
    f.serve();
    assert_eq!(f.state().0, "uncertain");
    assert_eq!(
        f.with_store(|store| store.tracker_task("task-test").unwrap()),
        None
    );
    assert_eq!(
        fs::read_to_string(f.home.join("writer-calls"))
            .unwrap()
            .lines()
            .count(),
        1
    );
}

#[test]
fn writer_receives_only_allowed_environment() {
    let f = Fixture::new();
    f.script(
        "noko-wrike-writer",
        r#"/usr/bin/env > "$HOME/writer-env"
printf '%s\n' '{"data":{"createTask":{"task":{"id":"remote-test"}}}}'"#,
    );
    f.enqueue("ownership");
    f.serve();
    assert_eq!(f.state().0, "delivered");
    let environment = fs::read_to_string(f.home.join("writer-env")).unwrap();
    assert!(
        environment
            .lines()
            .any(|line| line == format!("HOME={}", f.home.display()))
    );
    assert!(
        environment
            .lines()
            .any(|line| line == "WRIKE_GATEWAY_API_BASE_URL=https://example.invalid")
    );
    assert!(
        !environment
            .lines()
            .any(|line| line.starts_with("SPECIALIST_TEST_SECRET="))
    );
}

#[test]
fn shutdown_waits_for_tracker_and_finalizes_outbox() {
    use std::process::Stdio;
    use std::time::{Duration, Instant};
    let f = Fixture::new();
    f.script(
        "noko-wrike-writer",
        "echo $$ > \"$HOME/tracker-pid\"\nexec /bin/sleep 60",
    );
    f.enqueue("ownership");
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", &f.home)
        .env("NOKO_STATE_DIR", f.home.join("noko-state"))
        .env("NOKO_SPECIALIST_TEST_RUNNER", "1")
        .current_dir(&f.home)
        .args([
            "specialist",
            "serve",
            "--state-root",
            "state",
            "--transport-config",
            "transport.json",
        ])
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(60);
    while !f.home.join("tracker-pid").exists() {
        if let Some(status) = child.try_wait().unwrap() {
            panic!("serve exited before tracker started: {status}");
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            panic!("tracker did not start");
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let pid = fs::read_to_string(f.home.join("tracker-pid")).unwrap();
    assert!(
        Command::new("kill")
            .args(["-TERM", &child.id().to_string()])
            .status()
            .unwrap()
            .success()
    );
    let deadline = Instant::now() + Duration::from_secs(15);
    while child.try_wait().unwrap().is_none() {
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            panic!("serve did not stop");
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(child.wait().unwrap().success());
    assert!(
        !Command::new("kill")
            .args(["-0", pid.trim()])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success()
    );
    assert_ne!(f.state().0, "delivering");
}
