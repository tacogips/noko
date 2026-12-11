#[path = "support/short_socket.rs"]
mod short_socket;

use noko_session::{SessionId, SessionStore};
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    process::{Command, Output},
};

struct MonitorTestServer(std::process::Child);
impl Drop for MonitorTestServer {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

struct Harness {
    _dir: tempfile::TempDir,
    _home_dir: tempfile::TempDir,
    home: PathBuf,
    cwd: PathBuf,
    store: PathBuf,
    scenario: PathBuf,
}
impl Harness {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let cwd = dir.path().canonicalize().unwrap();
        let home_dir = short_socket::home();
        let home = home_dir.path().canonicalize().unwrap();
        let workflow = cwd.join(".noko/workflows/simple");
        std::fs::create_dir_all(&workflow).unwrap();
        let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
        std::fs::copy(
            fixture.join("workflow.json"),
            workflow.join("workflow.json"),
        )
        .unwrap();
        let scenario = cwd.join("scenario.json");
        std::fs::copy(fixture.join("scenario.json"), &scenario).unwrap();
        Self {
            store: cwd.join("sessions"),
            scenario,
            home,
            cwd,
            _dir: dir,
            _home_dir: home_dir,
        }
    }
    fn run(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .env("HOME", &self.home)
            .env("NOKO_STATE_DIR", self.cwd.join("state"))
            .current_dir(&self.cwd)
            .args(args)
            .output()
            .unwrap()
    }
    fn success(&self, args: &[&str]) -> Output {
        let out = self.run(args);
        assert!(
            out.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        out
    }
    fn create(&self, name: &str, scope: &str) {
        self.success(&[
            "instance",
            "create",
            name,
            "--workflow",
            "simple",
            "--instance-scope",
            scope,
            "--variables",
            r#"{"shared":"instance","onlyInstance":42}"#,
            "--env",
            "TEST_INSTANCE=synthetic",
        ]);
    }
    fn workflow(&self, extra: &[&str]) -> Output {
        let mut args = vec![
            "run",
            "simple",
            "--from-registry",
            "--mock-scenario",
            self.scenario.to_str().unwrap(),
            "--session-store",
            self.store.to_str().unwrap(),
            "--output",
            "json",
        ];
        args.extend_from_slice(extra);
        self.run(&args)
    }
    fn snapshot(&self, output: &Output) -> noko_session::SessionSnapshot {
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let result: Value = serde_json::from_slice(&output.stdout).unwrap();
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&self.store).unwrap(),
        );
        store
            .load(&SessionId::new(result["sessionId"].as_str().unwrap()).unwrap())
            .unwrap()
    }
}

#[test]
fn direct_run_rejects_enabled_autonomous_pool() {
    for (pool, expected) in [
        (None, 0),
        (Some(json!({"enabled": false})), 0),
        (Some(json!({"enabled": true})), 2),
        (Some(json!({"maxSlots": 2})), 2),
    ] {
        let h = Harness::new();
        let path = h.cwd.join(".noko/workflows/simple/workflow.json");
        let mut definition: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        if let Some(pool) = pool {
            definition["defaults"] = json!({"autonomousPool": pool});
        }
        std::fs::write(&path, serde_json::to_vec(&definition).unwrap()).unwrap();
        let output = h.workflow(&[]);
        assert_eq!(
            output.status.code(),
            Some(expected),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        if expected == 2 {
            assert!(
                String::from_utf8_lossy(&output.stderr)
                    .contains("autonomousPool is only available under noko serve")
            );
        }
    }
}

#[test]
fn direct_run_does_not_attach_opted_in_monitor() {
    let h = Harness::new();
    let path = h.cwd.join(".noko/workflows/simple/workflow.json");
    let mut definition: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    definition["defaults"] = json!({"monitorInstance": {"enabled": true}});
    std::fs::write(&path, serde_json::to_vec(&definition).unwrap()).unwrap();
    std::fs::create_dir_all(&h.store).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&h.store, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let mut serve = MonitorTestServer(
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["serve", "--port", "0", "--session-store"])
            .arg(&h.store)
            .env("HOME", &h.home)
            .env("NOKO_STATE_DIR", h.cwd.join("state"))
            .current_dir(&h.cwd)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap(),
    );
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(
        serve.0.try_wait().unwrap().is_none(),
        "serve exited before the direct run"
    );
    let mut snapshot = h.snapshot(&h.workflow(&[]));
    // Keep the actual direct-run snapshot eligible across discovery scans.
    snapshot.status = noko_session::SessionStatus::Running;
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&h.store).unwrap(),
    );
    store.save(&snapshot).unwrap();
    std::thread::sleep(std::time::Duration::from_secs(3));
    serve.0.kill().unwrap();
    serve.0.wait().unwrap();
    let db = noko_store_sqlite::schema::open(&h.store).unwrap();
    let count: i64 = db
        .connection()
        .query_row(
            "SELECT count(*) FROM workflow_monitor_authority WHERE session_id = ?1",
            [snapshot.session_id.as_str()],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(count, 0, "direct run created monitor authority");
}

#[test]
fn save_instance_conflicts_with_resume_session() {
    let h = Harness::new();
    let result = h.workflow(&["--save-instance", "saved", "--resume-session-id", "session"]);
    assert_eq!(result.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&result.stderr).contains("--save-instance"));
}

#[test]
fn instance_variables_merge_with_cli_overrides() {
    let h = Harness::new();
    h.create("dev", "project");
    let snapshot = h.snapshot(&h.workflow(&[
        "--instance",
        "dev",
        "--var",
        "shared=cli",
        "--var",
        "onlyCli=true",
    ]));
    assert_eq!(snapshot.variables["shared"], json!("cli"));
    assert_eq!(snapshot.variables["onlyInstance"], json!(42));
    assert_eq!(snapshot.variables["onlyCli"], json!(true));
}

#[test]
fn missing_and_workflow_mismatch_fail() {
    let h = Harness::new();
    let missing = h.workflow(&["--instance", "missing"]);
    assert_eq!(missing.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&missing.stderr).contains("INSTANCE_NOT_FOUND"));
    h.create("dev", "project");
    let path = h.cwd.join(".noko/instances/dev.json");
    let mut record: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    record["workflowId"] = json!("different");
    std::fs::write(path, serde_json::to_vec(&record).unwrap()).unwrap();
    let mismatch = h.workflow(&["--instance", "dev"]);
    assert_eq!(mismatch.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&mismatch.stderr).contains("INSTANCE_WORKFLOW_MISMATCH"));
}

#[test]
fn saved_instance_roundtrip_and_user_scope() {
    let h = Harness::new();
    h.create("base", "user");
    let env_file = h.cwd.join("instance.env");
    std::fs::write(&env_file, "FILE_SECRET=synthetic-secret-value\n").unwrap();
    let base_path = h.home.join(".noko/instances/base.json");
    let mut base: Value = serde_json::from_slice(&std::fs::read(&base_path).unwrap()).unwrap();
    base["configuration"]["environmentFilePath"] = json!(env_file);
    std::fs::write(base_path, serde_json::to_vec(&base).unwrap()).unwrap();
    let output = h.workflow(&[
        "--instance",
        "base",
        "--instance-scope",
        "user",
        "--var",
        "shared=cli",
        "--save-instance",
        "saved",
    ]);
    h.snapshot(&output);
    let saved_path = h.home.join(".noko/instances/saved.json");
    assert!(!h.cwd.join(".noko/instances/saved.json").exists());
    let bytes = std::fs::read(&saved_path).unwrap();
    let saved: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(saved["workflowId"], "simple");
    assert_eq!(saved["workflowScope"], "auto");
    assert_eq!(
        saved["configuration"]["environmentVariables"]["TEST_INSTANCE"],
        "synthetic"
    );
    assert_eq!(
        saved["configuration"]["environmentFilePath"],
        json!(env_file)
    );
    assert!(
        !String::from_utf8(bytes)
            .unwrap()
            .contains("synthetic-secret-value")
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(saved_path).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
    let snapshot = h.snapshot(&h.workflow(&["--instance", "saved", "--instance-scope", "user"]));
    assert_eq!(snapshot.variables["shared"], json!("cli"));
    assert_eq!(snapshot.variables["onlyInstance"], json!(42));
}

#[test]
fn save_instance_requires_launch_admission() {
    let h = Harness::new();
    let saved = h.cwd.join(".noko/instances/saved.json");
    let rejected = h.workflow(&["--save-instance", "saved", "--entry-step", "does-not-exist"]);
    assert!(!rejected.status.success());
    assert!(!saved.exists(), "rejected launch saved an instance");

    h.snapshot(&h.workflow(&["--save-instance", "saved"]));
    assert!(saved.exists(), "admitted launch did not save an instance");
}

#[test]
fn default_identity_and_invalid_scope() {
    let h = Harness::new();
    h.snapshot(&h.workflow(&["--instance", "default"]));
    assert_eq!(
        h.workflow(&["--instance-scope", "all"]).status.code(),
        Some(2)
    );
    let output = h.workflow(&["--instance-scope", "project"]);
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("--instance-scope requires"));
}

#[test]
fn instance_working_directory_cannot_change_registered_workflow() {
    let h = Harness::new();
    h.create("dev", "project");
    let other = h.cwd.join("other-project");
    let workflow = other.join(".noko/workflows/simple");
    std::fs::create_dir_all(&workflow).unwrap();
    let original = std::fs::read(h.cwd.join(".noko/workflows/simple/workflow.json")).unwrap();
    let mut definition: Value = serde_json::from_slice(&original).unwrap();
    definition["id"] = json!("different");
    std::fs::write(
        workflow.join("workflow.json"),
        serde_json::to_vec(&definition).unwrap(),
    )
    .unwrap();
    let path = h.cwd.join(".noko/instances/dev.json");
    let mut instance: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    instance["configuration"]["workingDirectory"] = json!(other);
    std::fs::write(path, serde_json::to_vec(&instance).unwrap()).unwrap();
    let output = h.workflow(&["--instance", "dev"]);
    assert_eq!(output.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&output.stderr).contains("INSTANCE_WORKFLOW_MISMATCH"));
}

#[test]
fn interrupted_instance_variables_survive_store_reopen_and_rerun() {
    let h = Harness::new();
    h.create("dev", "project");
    let interrupted = h.workflow(&[
        "--instance",
        "dev",
        "--var",
        "shared=cli",
        "--max-steps",
        "1",
    ]);
    assert_eq!(interrupted.status.code(), Some(1));
    let listed = h.success(&[
        "session",
        "list",
        "--session-store",
        h.store.to_str().unwrap(),
        "--output",
        "json",
    ]);
    let sessions: Value = serde_json::from_slice(&listed.stdout).unwrap();
    let id = sessions[0]["sessionId"].as_str().unwrap();
    {
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&h.store).unwrap(),
        );
        let snapshot = store.load(&SessionId::new(id).unwrap()).unwrap();
        assert_eq!(snapshot.variables["shared"], json!("cli"));
        assert_eq!(snapshot.variables["onlyInstance"], json!(42));
    }
    // Environment and working directory recovery require the pending launchOverrides work.
    let rerun = h.success(&[
        "session",
        "rerun",
        id,
        "one",
        "--session-store",
        h.store.to_str().unwrap(),
        "--mock-scenario",
        h.scenario.to_str().unwrap(),
        "--output",
        "json",
    ]);
    let snapshot = h.snapshot(&rerun);
    assert_eq!(snapshot.variables["shared"], json!("cli"));
    assert_eq!(snapshot.variables["onlyInstance"], json!(42));
}

fn relative_user_instance(h: &Harness) -> (PathBuf, PathBuf) {
    h.create("relative", "user");
    std::fs::write(
        &h.scenario,
        r#"{"mode":"strict","nodes":{"one":[{"output":{"value":1}}]}}"#,
    )
    .unwrap();
    let instance_dir = h.home.join(".noko/instances");
    let instance_path = instance_dir.join("relative.json");
    let work = instance_dir.join("work");
    let workflow = work.join(".noko/workflows/simple");
    std::fs::create_dir_all(&workflow).unwrap();
    std::fs::write(
        workflow.join("workflow.json"),
        r#"{"id":"simple","nodes":[{"id":"one","kind":"agent"}],"steps":[{"id":"one","nodeId":"one"}]}"#,
    )
    .unwrap();
    let mut instance: Value =
        serde_json::from_slice(&std::fs::read(&instance_path).unwrap()).unwrap();
    instance["configuration"]["workingDirectory"] = json!("work");
    instance["configuration"]["environmentFilePath"] = json!("instance.env");
    std::fs::write(instance_path, serde_json::to_vec(&instance).unwrap()).unwrap();
    (instance_dir, work)
}

#[test]
fn user_instance_paths_resolve_from_instance_directory() {
    let h = Harness::new();
    let (instance_dir, _) = relative_user_instance(&h);
    std::fs::write(h.cwd.join("instance.env"), "FROM_INSTANCE=cwd-only\n").unwrap();
    let missing = h.workflow(&["--instance", "relative", "--instance-scope", "user"]);
    assert!(
        !missing.status.success(),
        "cwd-only environment file was accepted"
    );
    std::fs::write(
        instance_dir.join("instance.env"),
        "FROM_INSTANCE=synthetic\n",
    )
    .unwrap();
    let snapshot = h.snapshot(&h.workflow(&["--instance", "relative", "--instance-scope", "user"]));
    assert_eq!(
        snapshot.executions.len(),
        1,
        "instance working directory's one-step workflow must be selected"
    );
}

#[test]
fn saving_user_instance_rebases_paths_for_project_scope() {
    let h = Harness::new();
    let (instance_dir, work) = relative_user_instance(&h);
    let env_file = instance_dir.join("instance.env");
    std::fs::write(&env_file, "FROM_INSTANCE=synthetic\n").unwrap();
    h.snapshot(&h.workflow(&["--instance", "relative", "--save-instance", "saved"]));
    let saved_path = h.cwd.join(".noko/instances/saved.json");
    let saved: Value = serde_json::from_slice(&std::fs::read(saved_path).unwrap()).unwrap();
    assert_eq!(saved["configuration"]["workingDirectory"], json!(work));
    assert_eq!(
        saved["configuration"]["environmentFilePath"],
        json!(env_file)
    );
    let snapshot = h.snapshot(&h.workflow(&["--instance", "saved", "--instance-scope", "project"]));
    assert_eq!(snapshot.executions.len(), 1);
}

#[test]
#[cfg(unix)]
fn user_instance_environment_reaches_agent() {
    use std::os::unix::fs::PermissionsExt;

    let h = Harness::new();
    let (instance_dir, work) = relative_user_instance(&h);
    let workflow = work.join(".noko/workflows/simple");
    std::fs::write(workflow.join("workflow.json"), r#"{"id":"simple","nodeRegistry":[{"id":"one","nodeFile":"node.json"}],"steps":[{"id":"one","nodeId":"one"}]}"#).unwrap();
    std::fs::write(
        workflow.join("node.json"),
        r#"{"nodeType":"agent","executionBackend":"codex-agent","promptTemplate":"test"}"#,
    )
    .unwrap();
    let agent = h.home.join("fake-codex");
    std::fs::write(&agent, r##"#!/bin/sh
printf '%s\n' "$FROM_INSTANCE" > "$HOME/received-env"
printf '%s\n' "$HASH_VALUE" > "$HOME/received-hash"
printf '%s' "$EMPTY_VALUE" > "$HOME/received-empty"
printf '%s' "$MULTILINE_VALUE" > "$HOME/received-multiline"
pwd > "$HOME/received-cwd"
IFS= read -r init || exit 10
printf '%s\n' '{"id":0,"result":{}}'
IFS= read -r initialized || exit 11
IFS= read -r thread || exit 12
printf '%s\n' '{"id":1,"result":{"thread":{"id":"thread-1"}}}'
IFS= read -r turn || exit 13
printf '%s\n' '{"id":2,"result":{"turn":{"id":"turn-1"}}}'
printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed"}}}'
# Keep the synthetic server alive until the client closes the transport.
IFS= read -r shutdown || :
"##).unwrap();
    std::fs::set_permissions(&agent, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::write(
        instance_dir.join("instance.env"),
        format!(
            "FROM_INSTANCE=synthetic\nHASH_VALUE=a#b\nEMPTY_VALUE=\nMULTILINE_VALUE=\"first\nsecond\"\nNOKO_CODEX_AGENT_EXECUTABLE={}\n",
            agent.display()
        ),
    )
    .unwrap();
    let output = h.run(&[
        "run",
        "simple",
        "--from-registry",
        "--instance",
        "relative",
        "--instance-scope",
        "user",
        "--session-store",
        h.store.to_str().unwrap(),
        "--output",
        "json",
    ]);
    assert!(
        output.status.success(),
        "{}; fake agent wrote environment: {}; stdout: {}",
        String::from_utf8_lossy(&output.stderr),
        h.home.join("received-env").exists(),
        String::from_utf8_lossy(&output.stdout),
    );
    assert_eq!(
        std::fs::read_to_string(h.home.join("received-hash"))
            .unwrap()
            .trim(),
        "a#b"
    );
    assert_eq!(
        std::fs::read_to_string(h.home.join("received-empty")).unwrap(),
        ""
    );
    assert_eq!(
        std::fs::read_to_string(h.home.join("received-multiline")).unwrap(),
        "first\nsecond"
    );
    assert_eq!(
        std::fs::read_to_string(h.home.join("received-env"))
            .unwrap_or_else(|e| panic!("{e}: {}", String::from_utf8_lossy(&output.stderr)))
            .trim(),
        "synthetic"
    );
    assert_eq!(
        std::fs::read_to_string(h.home.join("received-cwd"))
            .unwrap()
            .trim(),
        work.to_str().unwrap()
    );
}
