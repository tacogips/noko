#![cfg(target_os = "macos")]

use noko_orchestrator::merge_queue::{
    MergeWorkspace,
    git::{GitMergeWorkspace, sandbox::NokoSandboxRunner},
};
use noko_sandbox::{HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy};
use std::{path::Path, process::Command, sync::Arc, time::Duration};

fn git(repo: &Path, args: &[&str]) -> String {
    let output = Command::new("/usr/bin/git")
        .current_dir(repo)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", repo)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_AUTHOR_NAME", "Synthetic")
        .env("GIT_AUTHOR_EMAIL", "author@example.invalid")
        .env("GIT_COMMITTER_NAME", "Synthetic")
        .env("GIT_COMMITTER_EMAIL", "author@example.invalid")
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap().trim().to_owned()
}

#[test]
fn workspace_gate_cannot_modify_git_metadata() {
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    let root = temp.path().canonicalize().unwrap();
    let repo = root.join("repo");
    let scratch = root.join("scratch");
    let host = HostPaths {
        app_root: root.join("app"),
        owner_home: root.join("owner"),
        state_dir: root.join("state"),
    };
    for path in [
        &repo,
        &scratch,
        &host.app_root,
        &host.owner_home,
        &host.state_dir,
    ] {
        std::fs::create_dir_all(path).unwrap();
    }
    git(&repo, &["init", "--quiet"]);
    std::fs::write(repo.join("file"), "content").unwrap();
    git(&repo, &["add", "file"]);
    git(&repo, &["commit", "--quiet", "-m", "initial"]);
    let tip = git(&repo, &["rev-parse", "HEAD"]);
    let common = repo.join(".git").canonicalize().unwrap();
    let target_ref = common.join("refs/heads/hostile");
    let config = common.join("config");
    let hook = common.join("hooks/pre-commit");
    std::fs::write(&target_ref, b"original ref\n").unwrap();
    std::fs::write(&hook, b"original hook\n").unwrap();
    let original_config = std::fs::read(&config).unwrap();
    let marker = scratch.join("gate-ran");
    let script = format!(
        "read -r label dir < .git; for f in config refs/heads/hostile hooks/pre-commit; do printf hostile > \"$dir/../../$f\" 2>/dev/null || :; done; printf ran > '{}'",
        marker.display()
    );
    let developer = Command::new("/usr/bin/xcode-select")
        .arg("-p")
        .output()
        .unwrap();
    assert!(developer.status.success());
    let developer = std::path::PathBuf::from(String::from_utf8(developer.stdout).unwrap().trim());
    let sandbox_git = developer.join("usr/bin/git");
    let policy = SandboxPolicy {
        backend: SandboxBackend::Seatbelt,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: repo.clone(),
        read_paths: vec![developer],
        write_paths: vec![repo.clone(), scratch.clone()],
        deny_write_paths: vec![],
        credential_paths: vec![],
        environment: [("PATH".into(), "/usr/bin:/bin".into())]
            .into_iter()
            .collect(),
    };
    let runner = NokoSandboxRunner::for_repository(
        sandbox_git,
        "/bin/sh".into(),
        vec!["-c".into(), script],
        policy,
        host,
        Duration::from_secs(10),
        &repo,
    )
    .unwrap();
    let workspace = GitMergeWorkspace::new(repo, scratch, Arc::new(runner)).unwrap();
    assert!(workspace.verify_integration(&tip).unwrap());
    assert_eq!(std::fs::read(marker).unwrap(), b"ran");
    assert_eq!(std::fs::read(target_ref).unwrap(), b"original ref\n");
    assert_eq!(std::fs::read(config).unwrap(), original_config);
    assert_eq!(std::fs::read(hook).unwrap(), b"original hook\n");
}
