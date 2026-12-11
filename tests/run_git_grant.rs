//! `run` binds noko/git-commit only when the operator opts in.
#![cfg(unix)]

mod support_git;

use std::{
    path::{Path, PathBuf},
    process::{Command, Output},
};
use support_git::{Repository, git, workflow};

struct Harness {
    _temp: tempfile::TempDir,
    root: PathBuf,
    /// The plugin listener's Unix socket needs a short HOME.
    home: tempfile::TempDir,
}

impl Harness {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::create_dir(root.join("flow")).unwrap();
        let home = tempfile::Builder::new()
            .prefix("nk-git-")
            .tempdir_in("/tmp")
            .unwrap();
        Self {
            _temp: temp,
            root,
            home,
        }
    }

    fn run(&self, definition: &str, working: &Path, flags: &[&str]) -> Output {
        std::fs::write(self.root.join("flow/workflow.json"), definition).unwrap();
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .env_clear()
            .env("HOME", self.home.path().canonicalize().unwrap())
            .env("PATH", "/usr/bin:/bin")
            .arg("run")
            .arg(self.root.join("flow"))
            .arg("--working-dir")
            .arg(working)
            .arg("--session-store")
            .arg(self.root.join("sessions"))
            .arg("--artifact-root")
            .arg(self.root.join("artifacts"))
            .args(["--output", "json"])
            .args(flags)
            .output()
            .unwrap()
    }
}

fn text(output: &Output) -> String {
    format!(
        "status={:?}\nstdout={}\nstderr={}",
        output.status.code(),
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
}

#[test]
fn git_commit_is_off_by_default() {
    let h = Harness::new();
    let repository = Repository::new(&h.root, true);
    let head = git(&repository.work, &["rev-parse", "HEAD"]);
    let output = h.run(&workflow(false, true), &repository.work, &[]);
    assert!(!output.status.success(), "{}", text(&output));
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("--allow-git-commit"),
        "{}",
        text(&output)
    );
    assert_eq!(git(&repository.work, &["rev-parse", "HEAD"]), head);
}

#[test]
fn opted_in_commit_uses_the_repository_identity_and_reports_the_grant() {
    let h = Harness::new();
    let repository = Repository::new(&h.root, true);
    let config = std::fs::read(repository.work.join(".git/config")).unwrap();
    let remote_head = git(&repository.remote, &["rev-parse", "main"]);
    let output = h.run(
        &workflow(false, true),
        &repository.work,
        &["--allow-git-commit"],
    );
    assert!(output.status.success(), "{}", text(&output));
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["status"], "completed", "{}", text(&output));
    let head = git(&repository.work, &["rev-parse", "HEAD"]);
    assert_eq!(
        result["output"]["git"]["commitHash"],
        head.as_str(),
        "{result}"
    );
    assert_eq!(result["output"]["git"]["status"], "committed", "{result}");
    assert_eq!(
        git(
            &repository.work,
            &["log", "-1", "--format=%an|%ae|%cn|%ce|%s"]
        ),
        "Fixture Author|fixture@example.invalid|Fixture Author|fixture@example.invalid|fixture commit"
    );
    assert_eq!(
        git(
            &repository.work,
            &["show", "--name-only", "--format=", "HEAD"]
        ),
        "a.txt"
    );
    assert_eq!(result["hostGrants"]["git"]["commit"], true, "{result}");
    assert_eq!(result["hostGrants"]["git"]["push"], false, "{result}");
    let record = h.root.join(format!(
        "artifacts/host-grants/{}.json",
        result["sessionId"].as_str().unwrap()
    ));
    assert!(record.is_file());
    // Nothing was pushed and the configuration is untouched.
    assert_eq!(git(&repository.remote, &["rev-parse", "main"]), remote_head);
    assert_eq!(
        std::fs::read(repository.work.join(".git/config")).unwrap(),
        config
    );
}

#[test]
fn push_needs_its_own_opt_in_and_refuses_local_remotes() {
    let h = Harness::new();
    let repository = Repository::new(&h.root, true);
    let remote_head = git(&repository.remote, &["rev-parse", "main"]);
    let base = git(&repository.work, &["rev-parse", "HEAD"]);
    let output = h.run(
        &workflow(true, true),
        &repository.work,
        &["--allow-git-commit"],
    );
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("--allow-git-push"),
        "{}",
        text(&output)
    );
    let output = h.run(
        &workflow(true, true),
        &repository.work,
        &["--allow-git-push"],
    );
    assert_eq!(output.status.code(), Some(2), "{}", text(&output));
    // The released binary never pushes to a local path.
    let output = h.run(
        &workflow(true, true),
        &repository.work,
        &["--allow-git-commit", "--allow-git-push"],
    );
    assert!(!output.status.success(), "{}", text(&output));
    assert_eq!(git(&repository.remote, &["rev-parse", "main"]), remote_head);
    // The failed run committed first, so its authority is still on record.
    assert_eq!(git(&repository.work, &["rev-parse", "HEAD^"]), base);
    let records: Vec<_> = std::fs::read_dir(h.root.join("artifacts/host-grants"))
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect();
    assert_eq!(records.len(), 1, "{records:?}");
    let record: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&records[0]).unwrap()).unwrap();
    assert_eq!(record["hostGrants"]["git"]["commit"], true, "{record}");
    assert_eq!(record["hostGrants"]["git"]["push"], true, "{record}");
    assert_eq!(
        records[0].file_stem().and_then(|name| name.to_str()),
        record["sessionId"].as_str(),
    );
}

/// A git step honors a timeout; `git_timeout` covers cancellation.
#[test]
fn a_timeout_on_a_git_step_is_accepted() {
    let h = Harness::new();
    let repository = Repository::new(&h.root, true);
    let mut definition: serde_json::Value = serde_json::from_str(&workflow(false, true)).unwrap();
    definition["steps"][1]["timeoutMs"] = 300_000.into();
    let output = h.run(
        &definition.to_string(),
        &repository.work,
        &["--allow-git-commit"],
    );
    assert!(output.status.success(), "{}", text(&output));
    assert_eq!(
        git(&repository.work, &["log", "-1", "--format=%s"]),
        "fixture commit"
    );
}

#[test]
fn commit_requires_authored_allow_flag_and_repository_identity() {
    let h = Harness::new();
    let repository = Repository::new(&h.root, false);
    let output = h.run(
        &workflow(false, false),
        &repository.work,
        &["--allow-git-commit"],
    );
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("requires config.allowCommit=true"),
        "{}",
        text(&output)
    );
    let output = h.run(
        &workflow(false, true),
        &repository.work,
        &["--allow-git-commit"],
    );
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("user.name and user.email"),
        "{}",
        text(&output)
    );
    let outside = h.root.join("plain");
    std::fs::create_dir(&outside).unwrap();
    let output = h.run(&workflow(false, true), &outside, &["--allow-git-commit"]);
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("top level of a git repository"),
        "{}",
        text(&output)
    );
}

/// `run` reports the step, repository and lock state that the session records.
#[test]
fn a_timed_out_git_step_reports_the_repository_state_in_the_session() {
    let h = Harness::new();
    let repository = Repository::new(&h.root, true);
    let head = git(&repository.work, &["rev-parse", "HEAD"]);
    let mut definition: serde_json::Value = serde_json::from_str(&workflow(false, true)).unwrap();
    definition["steps"][1]["timeoutMs"] = 1.into();
    let output = h.run(
        &definition.to_string(),
        &repository.work,
        &["--allow-git-commit"],
    );
    assert_eq!(output.status.code(), Some(1), "{}", text(&output));
    let record = std::fs::read_dir(h.root.join("artifacts/host-grants"))
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    let status = Command::new(env!("CARGO_BIN_EXE_noko"))
        .env_clear()
        .env("HOME", h.home.path().canonicalize().unwrap())
        .args(["session", "status"])
        .arg(record.file_stem().unwrap())
        .arg("--session-store")
        .arg(h.root.join("sessions"))
        .args(["--output", "json"])
        .output()
        .unwrap();
    let session: serde_json::Value = serde_json::from_slice(&status.stdout).unwrap();
    let commit = &session["executions"][1];
    assert_eq!(commit["failureKind"], "nodeTimeout", "{session}");
    let reason = commit["failureReason"].as_str().unwrap();
    assert!(reason.contains("main was not updated"), "{reason}");
    assert!(reason.contains("no git lock file remains"), "{reason}");
    let printed = String::from_utf8_lossy(&output.stderr).into_owned()
        + &String::from_utf8_lossy(&output.stdout);
    let step = commit["stepId"].as_str().unwrap();
    for part in [
        format!("git step '{step}' timed out in repository"),
        repository
            .work
            .canonicalize()
            .unwrap()
            .display()
            .to_string(),
        "main was not updated".to_owned(),
        "no git lock file remains".to_owned(),
    ] {
        assert!(printed.contains(&part), "{part}: {}", text(&output));
    }
    assert_eq!(git(&repository.work, &["rev-parse", "HEAD"]), head);
}
