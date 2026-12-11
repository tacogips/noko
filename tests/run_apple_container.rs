use std::{
    fs,
    path::PathBuf,
    process::{Command, Output},
};

struct Harness {
    home: tempfile::TempDir,
    root: PathBuf,
    store: PathBuf,
}

impl Harness {
    fn new() -> Self {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().canonicalize().unwrap();
        let store = root.join("sessions");
        Self { home, root, store }
    }
    fn command(&self) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_noko"));
        command
            .env_clear()
            .env("HOME", self.home.path().canonicalize().unwrap());
        command
    }
    fn register_apple(&self) {
        for args in [
            vec![
                "sandbox",
                "container",
                "register",
                "apple",
                "--runtime",
                "apple-container",
                "--image",
                "synthetic:local",
            ],
            vec!["sandbox", "container", "default", "apple"],
        ] {
            let output = self.command().args(args).output().unwrap();
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stderr)
            );
        }
    }
    fn run(&self, workflow: &str) -> Output {
        let fixture = self.root.join("workflow");
        fs::create_dir_all(&fixture).unwrap();
        fs::write(fixture.join("workflow.json"), workflow).unwrap();
        self.command()
            .arg("run")
            .arg(fixture)
            .arg("--session-store")
            .arg(&self.store)
            .output()
            .unwrap()
    }
    fn assert_no_session(&self) {
        let db = noko_store_sqlite::schema::open_strict_read_only(&self.store).unwrap();
        let count: i64 = db
            .connection()
            .query_row(
                "SELECT COUNT(*) FROM workflow_runtime_snapshots",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, 0);
    }
}

const DEFAULT_WORKFLOW: &str = r#"{"id":"apple_fixture","nodes":[{"id":"container","kind":"container","sandbox":{"backend":"container"},"container":{"command":["/bin/cat"],"runtime":"default"}}],"steps":[{"id":"container","nodeId":"container"}]}"#;
const CONCRETE_WORKFLOW: &str = r#"{"id":"apple_fixture","nodes":[{"id":"container","kind":"container","sandbox":{"backend":"container","container":{"runtime":"apple-container","image":"synthetic:local"}},"container":{"command":["/bin/cat"],"runtime":"apple-container","image":"synthetic:local"}}],"steps":[{"id":"container","nodeId":"container"}]}"#;

fn assert_not_admitted(output: &Output) {
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(125), "{stderr}");
    assert!(
        stderr.contains("Apple Container is not admitted on this host"),
        "{stderr}"
    );
}

/// Item 4: the failure names the missing runner, never a placeholder path or
/// the generic execution failure.
fn assert_missing_runner(output: &Output) {
    assert_not_admitted(output);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains("no Apple container runner"), "{stderr}");
    assert!(stderr.contains("[sandbox.apple_container]"), "{stderr}");
    assert!(!stderr.contains("/noko-apple-container"), "{stderr}");
    assert!(!stderr.contains("Workflow execution failed"), "{stderr}");
}

#[test]
fn run_apple_default_without_admission_exit_125() {
    let h = Harness::new();
    h.register_apple();
    assert_missing_runner(&h.run(DEFAULT_WORKFLOW));
    h.assert_no_session();
}

#[test]
fn run_apple_concrete_runtime_without_admission_exit_125() {
    let h = Harness::new();
    assert_missing_runner(&h.run(CONCRETE_WORKFLOW));
    h.assert_no_session();
}

#[test]
fn run_apple_admission_misconfigured_exit_125() {
    let h = Harness::new();
    h.register_apple();
    let config = h.root.join(".noko/config.toml");
    fs::write(&config, "[sandbox.apple_container]\nenabled = true\ncli_path = 'relative'\nallowed_versions = ['1.6.1']\n").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&config, fs::Permissions::from_mode(0o600)).unwrap();
    }
    let output = h.run(DEFAULT_WORKFLOW);
    assert_not_admitted(&output);
    let stderr = String::from_utf8_lossy(&output.stderr);
    if cfg!(target_os = "macos") {
        assert!(
            stderr.contains("invalid configuration") || stderr.contains("verification failed"),
            "{stderr}"
        );
    } else {
        assert!(stderr.contains("unsupported host"), "{stderr}");
    }
    h.assert_no_session();
}

#[test]
fn run_non_apple_workflow_unaffected() {
    let h = Harness::new();
    let fixture = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    let output = h
        .command()
        .arg("run")
        .arg(&fixture)
        .arg("--mock-scenario")
        .arg(fixture.join("scenario.json"))
        .arg("--session-store")
        .arg(&h.store)
        .args(["--output", "json"])
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(0), "{stderr}");
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["status"], "completed");
    assert!(
        result["sessionId"]
            .as_str()
            .is_some_and(|id| !id.is_empty())
    );
    let db = noko_store_sqlite::schema::open_strict_read_only(&h.store).unwrap();
    let count: i64 = db
        .connection()
        .query_row(
            "SELECT COUNT(*) FROM workflow_runtime_snapshots",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(count, 1);
}

#[test]
fn run_docker_and_podman_are_not_apple() {
    for runtime in ["docker", "podman"] {
        let h = Harness::new();
        let workflow = CONCRETE_WORKFLOW.replace("apple-container", runtime);
        let output = h.run(&workflow);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert_eq!(output.status.code(), Some(1), "{runtime}: {stderr}");
        assert!(stderr.contains("INVALID_EXECUTION"), "{runtime}: {stderr}");
        assert!(!stderr.contains("Apple Container"), "{runtime}: {stderr}");
    }
}

#[path = "run_apple_container/positive.rs"]
mod positive;
