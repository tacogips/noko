#![cfg(unix)]
use noko_fsafe::Root;
use noko_orchestrator::worktree::{WorktreeError, WorktreeManager};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    process::Command,
};
use uuid::Uuid;

struct Fixture {
    _tmp: tempfile::TempDir,
    repo: PathBuf,
    git: PathBuf,
    manager: WorktreeManager,
}
impl Fixture {
    fn new() -> Self {
        let path = std::env::var("PATH").expect("PATH is required to find git");
        let git = std::env::split_paths(&path)
            .map(|p| p.join("git"))
            .find(|p| p.is_file())
            .expect("git was not found on PATH")
            .canonicalize()
            .unwrap();
        let tmp = tempfile::tempdir().unwrap();
        let base = tmp.path().canonicalize().unwrap();
        let repo = base.join("repo");
        let worktrees = base.join("worktrees");
        std::fs::create_dir(&repo).unwrap();
        std::fs::create_dir(&worktrees).unwrap();
        run(&git, &repo, &["init", "-q"]);
        run(&git, &repo, &["config", "user.name", "Fixture"]);
        run(
            &git,
            &repo,
            &["config", "user.email", "fixture@example.invalid"],
        );
        std::fs::write(repo.join("file"), "original\n").unwrap();
        std::fs::write(repo.join(".env.secret"), "original\n").unwrap();
        std::fs::create_dir(repo.join("sub")).unwrap();
        std::fs::write(repo.join("sub/.env.local"), "original nested\n").unwrap();
        run(&git, &repo, &["add", "."]);
        run(&git, &repo, &["commit", "-qm", "initial"]);
        let env = BTreeMap::from([
            ("PATH".to_owned(), path),
            ("HOME".to_owned(), base.to_str().unwrap().to_owned()),
        ]);
        let manager = WorktreeManager::new(
            git.clone(),
            Root::open(&worktrees, true, None).unwrap(),
            env,
        )
        .unwrap();
        Self {
            _tmp: tmp,
            repo,
            git,
            manager,
        }
    }
    async fn create(&self) -> noko_orchestrator::worktree::WorktreeInfo {
        self.manager
            .create("topic", &self.repo, Uuid::now_v7())
            .await
            .unwrap()
    }
}
fn run(git: &Path, dir: &Path, args: &[&str]) -> String {
    let output = Command::new(git)
        .current_dir(dir)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .args(["-c", "commit.gpgsign=false", "-c", "maintenance.auto=false"])
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "git failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap()
}
#[tokio::test]
async fn worktree_isolated_from_user_checkout() {
    let f = Fixture::new();
    std::fs::write(f.repo.join("file"), "staged changes\n").unwrap();
    run(&f.git, &f.repo, &["add", "file"]);
    std::fs::write(f.repo.join("file"), "user changes\n").unwrap();
    let head = run(&f.git, &f.repo, &["rev-parse", "HEAD"]);
    let branch = run(&f.git, &f.repo, &["symbolic-ref", "HEAD"]);
    let index = run(&f.git, &f.repo, &["ls-files", "--stage"]);
    let info = f.create().await;
    assert_eq!(
        std::fs::read_to_string(info.path.join("file")).unwrap(),
        "original\n"
    );
    std::fs::write(info.path.join("file"), "drone changes\n").unwrap();
    assert_eq!(
        std::fs::read_to_string(f.repo.join("file")).unwrap(),
        "user changes\n"
    );
    f.manager.finalize(&info).await.unwrap();
    assert_eq!(head, run(&f.git, &f.repo, &["rev-parse", "HEAD"]));
    assert_eq!(branch, run(&f.git, &f.repo, &["symbolic-ref", "HEAD"]));
    assert_eq!(index, run(&f.git, &f.repo, &["ls-files", "--stage"]));
}
#[tokio::test]
async fn reserved_drone_worktree_is_reused_and_discarded() {
    let f = Fixture::new();
    let drone = Uuid::now_v7();
    let first = f.manager.create("topic", &f.repo, drone).await.unwrap();
    let replay = f.manager.create("topic", &f.repo, drone).await.unwrap();
    assert_eq!(first.path, replay.path);
    assert_eq!(first.branch, replay.branch);
    f.manager.discard(&replay).await.unwrap();
    assert!(!first.path.exists());
    let branches = run(&f.git, &f.repo, &["branch", "--list", &first.branch]);
    assert!(branches.trim().is_empty());
}
#[tokio::test]
async fn two_mutating_drones_get_distinct_branches() {
    let f = Fixture::new();
    let (a, b) = tokio::join!(
        f.manager.create("topic", &f.repo, Uuid::now_v7()),
        f.manager.create("topic", &f.repo, Uuid::now_v7())
    );
    let (a, b) = (a.unwrap(), b.unwrap());
    assert_ne!(a.branch, b.branch);
    assert_ne!(a.path, b.path);
    for info in [&a, &b] {
        run(
            &f.git,
            &f.repo,
            &[
                "show-ref",
                "--verify",
                &format!("refs/heads/{}", info.branch),
            ],
        );
    }
    let worktrees = run(&f.git, &f.repo, &["worktree", "list", "--porcelain"]);
    for info in [&a, &b] {
        assert!(
            worktrees
                .lines()
                .any(|line| line == format!("worktree {}", info.path.display()))
        );
    }
}
#[tokio::test]
async fn repository_configured_commands_never_run() {
    use std::os::unix::fs::PermissionsExt;
    let f = Fixture::new();
    std::fs::write(
        f.repo.join(".gitattributes"),
        "file filter=evil diff=evil\nequal filter=a=b\n",
    )
    .unwrap();
    std::fs::write(f.repo.join("equal"), "initial\n").unwrap();
    run(&f.git, &f.repo, &["add", ".gitattributes", "equal"]);
    run(&f.git, &f.repo, &["commit", "-qm", "attributes"]);

    for name in [
        "filter",
        "equal-filter",
        "textconv",
        "external",
        "fsmonitor",
        "hook",
        "checkout-hook",
    ] {
        let script = f.repo.join(format!("{name}-script"));
        let marker = f.repo.join(format!("{name}-marker"));
        std::fs::write(
            &script,
            format!("#!/bin/sh\ntouch '{}'\ncat\n", marker.display()),
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let hook = f.repo.join(".git/hooks/pre-commit");
    std::fs::copy(f.repo.join("hook-script"), &hook).unwrap();
    std::fs::set_permissions(&hook, std::fs::Permissions::from_mode(0o755)).unwrap();
    // Prove the pre-commit hook is executable before exercising manager operations.
    run(
        &f.git,
        &f.repo,
        &["commit", "--allow-empty", "-qm", "hook control"],
    );
    assert!(f.repo.join("hook-marker").exists());
    std::fs::remove_file(f.repo.join("hook-marker")).unwrap();
    let checkout_hook = f.repo.join(".git/hooks/post-checkout");
    std::fs::copy(f.repo.join("checkout-hook-script"), &checkout_hook).unwrap();
    std::fs::set_permissions(&checkout_hook, std::fs::Permissions::from_mode(0o755)).unwrap();
    let control = f.repo.parent().unwrap().join("control-worktree");
    run(
        &f.git,
        &f.repo,
        &["worktree", "add", "--detach", control.to_str().unwrap()],
    );
    assert!(f.repo.join("checkout-hook-marker").exists());
    run(
        &f.git,
        &f.repo,
        &["worktree", "remove", control.to_str().unwrap()],
    );
    std::fs::remove_file(f.repo.join("checkout-hook-marker")).unwrap();
    for (key, script) in [
        ("filter.evil.clean", "filter-script"),
        ("filter.a=b.clean", "equal-filter-script"),
        ("diff.evil.textconv", "textconv-script"),
        ("diff.external", "external-script"),
        ("core.fsmonitor", "fsmonitor-script"),
    ] {
        run(
            &f.git,
            &f.repo,
            &["config", key, f.repo.join(script).to_str().unwrap()],
        );
    }
    std::fs::write(f.repo.join("file"), "changed\n").unwrap();
    std::fs::write(f.repo.join("equal"), "changed\n").unwrap();
    // Each planted command must be observed under ordinary Git before we
    // assert that the hardened manager suppresses it.
    run(&f.git, &f.repo, &["add", "file", "equal"]);
    assert!(f.repo.join("filter-marker").exists());
    assert!(f.repo.join("equal-filter-marker").exists());
    run(&f.git, &f.repo, &["diff", "HEAD", "--", "file"]);
    assert!(f.repo.join("external-marker").exists());
    run(
        &f.git,
        &f.repo,
        &["diff", "--no-ext-diff", "--textconv", "HEAD", "--", "file"],
    );
    assert!(f.repo.join("textconv-marker").exists());
    run(&f.git, &f.repo, &["status", "--porcelain"]);
    assert!(f.repo.join("fsmonitor-marker").exists());
    for name in [
        "filter",
        "equal-filter",
        "textconv",
        "external",
        "fsmonitor",
    ] {
        std::fs::remove_file(f.repo.join(format!("{name}-marker"))).unwrap();
    }
    f.manager.dirty_patch(&f.repo, &[]).await.unwrap();
    let info = f.create().await;
    f.manager.finalize(&info).await.unwrap();
    for name in [
        "filter",
        "equal-filter",
        "textconv",
        "external",
        "fsmonitor",
        "hook",
        "checkout-hook",
    ] {
        assert!(
            !f.repo.join(format!("{name}-marker")).exists(),
            "{name} ran"
        );
    }
}
#[tokio::test]
async fn dirty_patch_excludes_env_and_untracked() {
    use std::os::unix::fs::PermissionsExt;
    let f = Fixture::new();
    std::fs::write(f.repo.join("sub/hidden.txt"), "initial\n").unwrap();
    run(&f.git, &f.repo, &["add", "sub/hidden.txt"]);
    run(&f.git, &f.repo, &["commit", "-qm", "nested"]);
    std::fs::write(f.repo.join("sub/hidden.txt"), "nested hidden content\n").unwrap();
    let marker = f.repo.join("external-diff-marker");
    let script = f.repo.join("external-diff");
    std::fs::write(
        &script,
        format!("#!/bin/sh\ntouch '{}'\n", marker.display()),
    )
    .unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    run(
        &f.git,
        &f.repo,
        &["config", "diff.external", script.to_str().unwrap()],
    );
    run(&f.git, &f.repo, &["config", "color.ui", "always"]);
    run(&f.git, &f.repo, &["config", "diff.noprefix", "true"]);
    std::fs::write(f.repo.join("file"), "changed\n").unwrap();
    std::fs::write(f.repo.join(".env.secret"), "secret\n").unwrap();
    std::fs::write(f.repo.join("sub/.env.local"), "nested secret value\n").unwrap();
    std::fs::write(f.repo.join("untracked"), "untracked\n").unwrap();
    let patch = String::from_utf8(f.manager.dirty_patch(&f.repo, &[]).await.unwrap()).unwrap();
    assert!(!marker.exists());
    assert!(patch.starts_with("diff --git a/"));
    assert!(!patch.contains("\x1b["));
    assert!(patch.contains("changed"));
    assert!(!patch.contains("secret"));
    assert!(!patch.contains("sub/.env.local"));
    assert!(!patch.contains("nested secret value"));
    assert!(!patch.contains("untracked"));
    assert!(patch.contains("nested hidden content"));
    let filtered = String::from_utf8(
        f.manager
            .dirty_patch(&f.repo, &["**/hidden.txt".into()])
            .await
            .unwrap(),
    )
    .unwrap();
    assert!(!filtered.contains("nested hidden content"));
    assert!(matches!(
        f.manager.dirty_patch(&f.repo, &[":(top)file".into()]).await,
        Err(WorktreeError::Invalid(_))
    ));
    let filtered_file = String::from_utf8(
        f.manager
            .dirty_patch(&f.repo, &["file".into()])
            .await
            .unwrap(),
    )
    .unwrap();
    assert!(!filtered_file.contains("changed"));
    assert!(filtered_file.contains("nested hidden content"));
}
#[tokio::test]
async fn finalize_keeps_branch_removes_dir() {
    let f = Fixture::new();
    let info = f.create().await;
    std::fs::write(info.path.join("file"), "drone\n").unwrap();
    run(&f.git, &info.path, &["add", "file"]);
    run(
        &f.git,
        &info.path,
        &["-c", "core.hooksPath=/dev/null", "commit", "-qm", "drone"],
    );
    let report = f.manager.finalize(&info).await.unwrap();
    assert_eq!(report.commits.len(), 1);
    assert_eq!(report.branch, info.branch);
    assert!(!info.path.exists());
    assert_eq!(
        run(&f.git, &f.repo, &["rev-parse", &info.branch]).trim(),
        report.commits[0]
    );
}
#[tokio::test]
async fn rejects_non_git_root() {
    let f = Fixture::new();
    assert!(matches!(
        f.manager
            .create("topic", &f.repo.join("sub"), Uuid::now_v7())
            .await,
        Err(WorktreeError::Invalid(_))
    ));
    let outside = f.repo.parent().unwrap().join("outside");
    std::fs::create_dir(&outside).unwrap();
    assert!(
        f.manager
            .create("topic", &outside, Uuid::now_v7())
            .await
            .is_err()
    );
}
#[tokio::test]
async fn rejects_symlinked_repo_root() {
    let f = Fixture::new();
    let link = f.repo.parent().unwrap().join("link");
    std::os::unix::fs::symlink(&f.repo, &link).unwrap();
    assert!(matches!(
        f.manager.create("topic", &link, Uuid::now_v7()).await,
        Err(WorktreeError::Fsafe(_) | WorktreeError::Invalid(_))
    ));
}

#[tokio::test]
async fn cancelled_create_does_not_create_a_worktree() {
    let f = Fixture::new();
    let cancel = tokio_util::sync::CancellationToken::new();
    cancel.cancel();
    let id = Uuid::now_v7();
    assert!(matches!(
        f.manager
            .create_with_cancel("topic", &f.repo, id, cancel)
            .await,
        Err(WorktreeError::Lock(noko_flock::FlockError::Cancelled))
    ));
    let list = run(&f.git, &f.repo, &["worktree", "list", "--porcelain"]);
    assert!(!list.contains(&id.to_string()));
}

#[tokio::test]
async fn create_reports_lock_timeout() {
    use std::os::fd::AsFd;
    use std::time::Duration;
    let mut f = Fixture::new();
    let lock_root = f.repo.parent().unwrap().join("worktrees/.locks");
    std::fs::create_dir(&lock_root).unwrap();
    let lock_root = Root::open(&lock_root, true, None).unwrap();
    let digest = ring::digest::digest(&ring::digest::SHA256, f.repo.as_os_str().as_encoded_bytes());
    let name: String = digest.as_ref().iter().map(|b| format!("{b:02x}")).collect();
    let held = noko_flock::LockFile::open_at(lock_root.as_fd(), &name).unwrap();
    held.lock(noko_flock::LockMode::Exclusive).unwrap();
    f.manager = f.manager.with_lock_timeout(Duration::from_millis(20));
    assert!(matches!(
        f.manager.create("topic", &f.repo, Uuid::now_v7()).await,
        Err(WorktreeError::LockTimeout)
    ));
}

#[test]
fn crate_has_no_direct_git_command() {
    fn check(dir: &Path) {
        for entry in std::fs::read_dir(dir).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                check(&path);
            } else if path.extension().is_some_and(|ext| ext == "rs") {
                let source = std::fs::read_to_string(&path).unwrap();
                let compact: String = source.chars().filter(|c| !c.is_whitespace()).collect();
                assert!(
                    !compact.contains("process::Command")
                        && !compact.contains("tokio::process")
                        && !compact.contains("Command::new("),
                    "{}",
                    path.display()
                );
            }
        }
    }
    let src = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("src");
    check(&src);
    let worktree = std::fs::read_to_string(src.join("worktree.rs")).unwrap();
    assert_eq!(worktree.matches("CommandSpec::new(").count(), 1);
}
