use serde_json::Value;
use std::{
    path::{Path, PathBuf},
    process::{Command, Output},
    time::{Duration, Instant},
};

struct Harness {
    home: tempfile::TempDir,
    store: PathBuf,
}
impl Harness {
    fn new() -> Self {
        let home = tempfile::tempdir().unwrap();
        let store = home.path().canonicalize().unwrap().join("sessions");
        Self { home, store }
    }
    fn command(&self) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_noko"));
        command
            .env_clear()
            .env("HOME", self.home.path().canonicalize().unwrap());
        command
    }
    fn run(&self, args: &[&str]) -> Output {
        self.command().args(args).output().unwrap()
    }
    fn fixture(&self, name: &str) -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/run")
            .join(name)
    }
    fn run_fixture(&self, name: &str, extra: &[&str]) -> Output {
        self.run_fixture_with_store(name, extra, true)
    }
    fn run_fixture_with_store(
        &self,
        name: &str,
        extra: &[&str],
        use_default_store: bool,
    ) -> Output {
        let fixture = self.fixture(name);
        let scenario = fixture.join("scenario.json");
        let mut command = self.command();
        command.arg("run").arg(&fixture);
        if use_default_store {
            command.arg("--session-store").arg(&self.store);
        }
        if scenario.exists() {
            command.arg("--mock-scenario").arg(scenario);
        }
        command.args(extra).output().unwrap()
    }
    fn rows(&self) -> Vec<Value> {
        let db = noko_store_sqlite::schema::open_strict_read_only(&self.store).unwrap();
        let mut statement = db
            .connection()
            .prepare("SELECT header_json FROM workflow_runtime_snapshots ORDER BY session_id")
            .unwrap();
        statement
            .query_map([], |row| row.get::<_, String>(0))
            .unwrap()
            .map(|row| serde_json::from_str(&row.unwrap()).unwrap())
            .collect()
    }
}
fn text(output: &[u8]) -> &str {
    std::str::from_utf8(output).unwrap()
}
fn summary(output: &Output) -> Value {
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn run_invalid_variables_is_usage() {
    let h = Harness::new();
    for args in [
        vec!["--variables", "not-json"],
        vec!["--variables", "@missing"],
        vec!["--variables", "[1]"],
        vec!["--variables-file", "missing"],
        vec!["--var", "bad"],
    ] {
        let mut all = vec!["run", "example"];
        all.extend(args);
        assert_eq!(h.run(&all).status.code(), Some(2), "{all:?}");
    }
}
#[test]
fn hidden_worker_mode_rejects_extra_args() {
    let h = Harness::new();
    for worker in ["__noko-private-workflow-worker", "__noko-node-worker"] {
        assert_eq!(h.run(&[worker, "extra"]).status.code(), Some(2));
    }
}
#[test]
fn run_rejects_invalid_arguments() {
    let h = Harness::new();
    for args in [
        vec!["run"],
        vec!["run", "workflow", "--unknown", "value"],
        vec!["run", "workflow", "--output", "json", "--output", "text"],
        vec!["run", "workflow", "--working-dir", "--output"],
        vec!["run", "workflow", "--stall-strategy", "bad"],
    ] {
        assert_eq!(h.run(&args).status.code(), Some(2), "{args:?}");
    }
}
#[test]
fn run_mock_workflow_completes_text() {
    let output = Harness::new().run_fixture("simple", &[]);
    assert_eq!(output.status.code(), Some(0), "{}", text(&output.stderr));
    assert_eq!(
        serde_json::from_slice::<Value>(&output.stdout).unwrap(),
        serde_json::json!({"value":2})
    );
    assert!(!output.stderr.is_empty());
}
#[test]
fn run_json_summary_shape() {
    let output = Harness::new().run_fixture("simple", &["--output", "json"]);
    assert_eq!(output.status.code(), Some(0), "{}", text(&output.stderr));
    let result = summary(&output);
    let object = result.as_object().unwrap();
    assert_eq!(object.len(), 5);
    assert_eq!(result["session"]["sessionId"], result["sessionId"]);
    assert_eq!(result["rootOutput"], result["output"]);
    assert!(result["sessionId"].as_str().is_some_and(|s| !s.is_empty()));
    assert_eq!(result["status"], "completed");
    assert_eq!(result["output"], serde_json::json!({"value":2}));
}
#[test]
fn run_jsonl_frames() {
    let output = Harness::new().run_fixture("simple", &["--output", "jsonl"]);
    assert_eq!(output.status.code(), Some(0), "{}", text(&output.stderr));
    let frames: Vec<Value> = text(&output.stdout)
        .lines()
        .map(|s| serde_json::from_str(s).unwrap())
        .collect();
    assert!(frames.iter().any(|f| f["type"] == "session.started"));
    assert!(frames.iter().any(|f| f["type"] == "step.completed"));
    assert!(frames.iter().any(|f| f["type"] == "session.finished"));
}
#[test]
fn run_unknown_workflow_fails() {
    assert_eq!(
        Harness::new()
            .run(&["run", "unknown-workflow"])
            .status
            .code(),
        Some(1)
    );
}
#[test]
fn run_unsupported_fanout_rejected_before_session() {
    let h = Harness::new();
    assert_eq!(
        h.run_fixture("fanout_write_ownership/rejections/isolated", &[])
            .status
            .code(),
        Some(1)
    );
    assert!(h.rows().is_empty());
}
#[test]
fn run_invalid_fanout_ownership_fixtures_are_rejected() {
    for (name, expected) in [
        ("empty", "Workflow failed validation"),
        ("overlap", "Workflow failed validation"),
        ("read-only", "Local publication is not supported"),
        ("unsafe-path", "Workflow failed validation"),
    ] {
        let h = Harness::new();
        let output = h.run_fixture(&format!("fanout_write_ownership/rejections/{name}"), &[]);
        assert_eq!(output.status.code(), Some(1), "{name}: {output:?}");
        assert!(
            text(&output.stderr).contains(expected),
            "{name}: {output:?}"
        );
        assert!(h.rows().is_empty(), "{name}: session was created");
    }
}
#[cfg(unix)]
#[test]
fn run_sigterm_cancels_within_grace() {
    let h = Harness::new();
    let fixture = h.fixture("slow");
    let mut child = h
        .command()
        .arg("run")
        .arg(&fixture)
        .arg("--mock-scenario")
        .arg(fixture.join("scenario.json"))
        .arg("--session-store")
        .arg(&h.store)
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        if h.store.join("runtime-message-log.sqlite").exists()
            && std::panic::catch_unwind(|| !h.rows().is_empty()).unwrap_or(false)
        {
            break;
        }
        assert!(Instant::now() < deadline, "session never started");
        assert!(
            child.try_wait().unwrap().is_none(),
            "process exited before session started"
        );
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(
        Command::new("/bin/kill")
            .args(["-TERM", &child.id().to_string()])
            .status()
            .unwrap()
            .success()
    );
    let deadline = Instant::now() + Duration::from_secs(7);
    loop {
        if let Some(status) = child.try_wait().unwrap() {
            assert_eq!(status.code(), Some(1));
            break;
        }
        if Instant::now() >= deadline {
            child.kill().unwrap();
            child.wait().unwrap();
            panic!("cancellation exceeded grace");
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(h.rows()[0]["status"], "cancelled");

    let timeout = Harness::new();
    let result = timeout.run_fixture("slow", &["--output", "json", "--timeout-ms", "500"]);
    assert_eq!(result.status.code(), Some(1), "{}", text(&result.stderr));
    assert_eq!(summary(&result)["status"], "timed_out");
    assert_eq!(timeout.rows()[0]["status"], "cancelled");
}
#[test]
fn run_container_default_unavailable_exit_125() {
    assert_eq!(
        Harness::new()
            .run_fixture("container_node", &[])
            .status
            .code(),
        Some(125)
    );
}
#[test]
fn run_resume_session() {
    let h = Harness::new();
    let output = h.run_fixture("simple", &["--output", "json"]);
    assert_eq!(output.status.code(), Some(0), "{}", text(&output.stderr));
    let id = summary(&output)["sessionId"].as_str().unwrap().to_owned();
    let before = h.rows();
    // A completed session is reported and never executed again.
    let finished = h.run_fixture("simple", &["--resume-session-id", &id, "--output", "json"]);
    assert_eq!(
        finished.status.code(),
        Some(0),
        "{}",
        text(&finished.stderr)
    );
    assert_eq!(summary(&finished)["status"], "completed");
    assert_eq!(h.rows(), before);
    for (fixture, session, message) in [
        (
            "simple",
            "unknown-session",
            "session not found or workflow mismatch",
        ),
        (
            "slow",
            id.as_str(),
            "session not found or workflow mismatch",
        ),
    ] {
        let result = h.run_fixture(fixture, &["--resume-session-id", session]);
        assert_eq!(result.status.code(), Some(1), "{}", text(&result.stderr));
        assert!(
            text(&result.stderr).contains(message),
            "{}",
            text(&result.stderr)
        );
        assert_eq!(h.rows(), before);
    }
}
#[test]
fn run_reads_no_env_outside_composition() {
    fn scan(path: &Path) {
        if path.is_dir() {
            for entry in std::fs::read_dir(path).unwrap() {
                scan(&entry.unwrap().path());
            }
        } else {
            let source = std::fs::read_to_string(path).unwrap();
            assert!(!source.contains("std::env::"), "{}", path.display());
            assert!(!source.contains("env::var"), "{}", path.display());
        }
    }
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/commands");
    scan(&root.join("run.rs"));
    scan(&root.join("run"));
}
#[test]
fn run_stall_override_invalid_for_definition_is_usage() {
    assert_eq!(
        Harness::new()
            .run_fixture("simple", &["--stall-check-interval-seconds", "300"])
            .status
            .code(),
        Some(2)
    );
}
#[test]
fn run_session_store_file_path_is_usage() {
    let h = Harness::new();
    let file = h.home.path().join("file");
    std::fs::write(&file, "x").unwrap();
    let output = h.run_fixture_with_store(
        "simple",
        &["--session-store", file.to_str().unwrap()],
        false,
    );
    assert_eq!(output.status.code(), Some(2), "{}", text(&output.stderr));
    assert!(text(&output.stderr).contains("session store path is not a directory:"));
}
#[test]
fn run_missing_instance_rejected_before_session() {
    let h = Harness::new();
    let output = h.run_fixture("simple", &["--instance", "missing"]);
    assert_eq!(output.status.code(), Some(1));
    assert!(text(&output.stderr).contains("INSTANCE_NOT_FOUND"));
}
#[test]
fn run_dash_dash_then_dash_ref_is_positional() {
    let h = Harness::new();
    let result = h.run(&["run", "--", "-missing"]);
    assert_eq!(result.status.code(), Some(1), "{}", text(&result.stderr));
}
