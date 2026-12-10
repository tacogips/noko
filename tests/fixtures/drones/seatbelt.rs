//! Real local Seatbelt subprocess check; the launcher itself remains fail-closed.
use noko_sandbox::{HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy};
use std::{path::Path, process::Command};

fn git(dir: &Path, args: &[&str]) {
    let result = Command::new("/usr/bin/git")
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .arg("-C")
        .arg(dir)
        .args(args)
        .output()
        .unwrap();
    assert!(
        result.status.success(),
        "git failed: {}",
        String::from_utf8_lossy(&result.stderr)
    );
}

fn confined(profile: &str, dir: &Path, command: &str, args: &[&str]) -> bool {
    let result = Command::new("/usr/bin/sandbox-exec")
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .arg("-p")
        .arg(profile)
        .arg(command)
        .args(args)
        .current_dir(dir)
        .output()
        .unwrap();
    if !result.status.success() && command.ends_with("/git") {
        eprintln!(
            "sandboxed git failed: {}",
            String::from_utf8_lossy(&result.stderr)
        );
    }
    result.status.success()
}

#[test]
fn seatbelt_workspace_git_restrictions_and_commit() {
    let tmp = tempfile::tempdir().unwrap();
    let base = tmp.path().canonicalize().unwrap();
    let checkout = base.join("checkout");
    let worktree = base.join("worktree");
    let app = base.join("app");
    let home = base.join("owner");
    let state = base.join("state");
    for path in [&checkout, &app, &home, &state] {
        std::fs::create_dir(path).unwrap();
    }
    git(&checkout, &["init", "-q"]);
    git(
        &checkout,
        &[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            "initial",
        ],
    );
    git(
        &checkout,
        &[
            "worktree",
            "add",
            "-q",
            "--detach",
            worktree.to_str().unwrap(),
        ],
    );
    let common = checkout.join(".git").canonicalize().unwrap();
    let host = HostPaths {
        app_root: app,
        owner_home: home,
        state_dir: state.clone(),
    };
    let mut policy = SandboxPolicy {
        backend: SandboxBackend::Seatbelt,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: state,
        read_paths: vec![worktree.clone()],
        write_paths: vec![],
        deny_write_paths: vec![
            common.join("config"),
            common.join("hooks"),
            common.join("info"),
        ],
        credential_paths: vec![],
        environment: Default::default(),
    };
    let xcode = Path::new("/Applications/Xcode.app/Contents/Developer");
    if xcode.is_dir() {
        policy.read_paths.push(xcode.to_path_buf());
    }
    let developer_tools = Path::new("/Library/Developer/CommandLineTools");
    if developer_tools.is_dir() {
        policy.read_paths.push(developer_tools.to_path_buf());
    }
    let render = |policy: &SandboxPolicy| {
        noko_sandbox::render_seatbelt_profile(
            &noko_sandbox::validate_sandbox_policy(policy, &host).unwrap(),
        )
        .unwrap()
    };
    let read_only = render(&policy);
    let write = |profile: &str, path: &Path| {
        confined(
            profile,
            &worktree,
            "/bin/sh",
            &["-c", "printf x >> \"$1\"", "sh", path.to_str().unwrap()],
        )
    };
    assert!(!write(&read_only, &worktree.join("denied")));
    policy.working_dir = worktree.clone();
    policy.write_paths = vec![worktree.clone(), common.clone()];
    let mutable = render(&policy);
    assert!(write(&mutable, &worktree.join("allowed")));
    for path in [
        common.join("config"),
        common.join("hooks/denied"),
        common.join("info/denied"),
        checkout.join(".git/config"),
    ] {
        assert!(
            !write(&mutable, &path),
            "protected path was writable: {}",
            path.display()
        );
    }
    let git_path = Command::new("/usr/bin/xcrun")
        .args(["--find", "git"])
        .output()
        .unwrap();
    assert!(git_path.status.success());
    let git_path = std::str::from_utf8(&git_path.stdout).unwrap().trim();
    assert!(confined(&mutable, &worktree, git_path, &["add", "allowed"]));
    assert!(confined(
        &mutable,
        &worktree,
        git_path,
        &[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-q",
            "-m",
            "sandbox test"
        ]
    ));
}
