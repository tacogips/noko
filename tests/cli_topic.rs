use std::{
    path::Path,
    process::{Command, Output},
};
fn run(home: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", home.canonicalize().unwrap())
        .current_dir(home)
        .output()
        .unwrap()
}
fn success(output: Output) -> String {
    assert!(output.status.success(), "{output:?}");
    String::from_utf8(output.stdout).unwrap()
}
#[test]
fn topic_create_gitrepo_validates_root() {
    let home = tempfile::tempdir().unwrap();
    assert!(
        Command::new("git")
            .args(["init", "-q"])
            .current_dir(home.path())
            .status()
            .unwrap()
            .success()
    );
    std::fs::create_dir(home.path().join("child")).unwrap();
    success(run(
        home.path(),
        &["topic", "create", "repo", "--repo", "child"],
    ));
    let shown = success(run(home.path(), &["topic", "show", "repo"]));
    let v: serde_json::Value = serde_json::from_str(&shown).unwrap();
    assert_eq!(
        v["kind"]["GitRepo"]["root_path"],
        home.path().canonicalize().unwrap().to_str().unwrap()
    );
    assert_eq!(
        run(
            home.path(),
            &["topic", "create", "bad", "--repo", "missing"]
        )
        .status
        .code(),
        Some(1)
    );
}
#[test]
fn topic_create_local_only_policy() {
    let home = tempfile::tempdir().unwrap();
    success(run(
        home.path(),
        &["topic", "create", "local", "--local-only"],
    ));
    let v: serde_json::Value =
        serde_json::from_str(&success(run(home.path(), &["topic", "show", "local"]))).unwrap();
    assert_eq!(v["allow_delegate_nodes"], serde_json::json!([]));
    assert_eq!(
        run(
            home.path(),
            &[
                "topic",
                "create",
                "bad",
                "--local-only",
                "--allow-node",
                "node"
            ]
        )
        .status
        .code(),
        Some(2)
    );
}
#[test]
fn topic_remote_ref_sync_mode_rejected() {
    let home = tempfile::tempdir().unwrap();
    assert_eq!(
        run(
            home.path(),
            &["topic", "create", "x", "--sync-mode", "remote-ref"]
        )
        .status
        .code(),
        Some(2)
    );
}
#[test]
fn topic_general_exists_by_default() {
    let home = tempfile::tempdir().unwrap();
    let v: serde_json::Value = serde_json::from_str(&success(run(
        home.path(),
        &["topic", "list", "--output", "json"],
    )))
    .unwrap();
    assert!(
        v["topics"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v["id"] == "topic:general")
    );
}
#[test]
fn topic_slug_validation_usage() {
    let home = tempfile::tempdir().unwrap();
    for name in ["Invalid", "-bad", "invalid_name"] {
        assert_eq!(
            run(home.path(), &["topic", "create", name]).status.code(),
            Some(2)
        );
    }
}

#[test]
fn set_policy_persists_and_sync_mode_requires_repo() {
    let home = tempfile::tempdir().unwrap();
    success(run(home.path(), &["topic", "create", "example"]));
    success(run(
        home.path(),
        &[
            "topic",
            "set-policy",
            "example",
            "--allow-delegate-tag",
            "rust",
            "--allow-node",
            "node",
            "--preferred-workflow",
            "wf",
        ],
    ));
    let value: serde_json::Value =
        serde_json::from_str(&success(run(home.path(), &["topic", "show", "example"]))).unwrap();
    assert_eq!(value["delegatable_tags"], serde_json::json!(["rust"]));
    assert_eq!(value["allow_delegate_nodes"], serde_json::json!(["node"]));
    assert_eq!(value["preferred_workflows"], serde_json::json!(["wf"]));
    let rejected = run(
        home.path(),
        &["topic", "set-policy", "example", "--sync-mode", "presynced"],
    );
    assert!(!rejected.status.success());
    assert!(
        String::from_utf8_lossy(&rejected.stderr).contains("sync mode requires a repository topic")
    );
    for args in [
        vec!["topic", "create", "bad", "--sync-mode", "bundle"],
        vec![
            "topic",
            "create",
            "bad",
            "--project",
            "--sync-mode",
            "bundle",
        ],
    ] {
        assert_eq!(run(home.path(), &args).status.code(), Some(2));
    }
}

#[test]
fn set_policy_updates_repo_sync_mode_and_clears_omitted_fields() {
    let home = tempfile::tempdir().unwrap();
    assert!(
        Command::new("git")
            .args(["init", "-q"])
            .current_dir(home.path())
            .status()
            .unwrap()
            .success()
    );
    success(run(
        home.path(),
        &[
            "topic",
            "create",
            "repo",
            "--repo",
            ".",
            "--allow-delegate-tag",
            "rust",
        ],
    ));
    success(run(
        home.path(),
        &["topic", "set-policy", "repo", "--sync-mode", "presynced"],
    ));
    let value: serde_json::Value =
        serde_json::from_str(&success(run(home.path(), &["topic", "show", "repo"]))).unwrap();
    assert_eq!(value["kind"]["GitRepo"]["sync_mode"], "PreSyncedCheckout");
    assert_eq!(value["delegatable_tags"], serde_json::json!([]));
}
