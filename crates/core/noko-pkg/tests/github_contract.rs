#[path = "../src/github.rs"]
mod github;

use github::{GitHubSource, checkout, git_executable};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use std::{future::Future, path::Path, pin::Pin, sync::Mutex};
use tokio_util::sync::CancellationToken;

const REV: &str = "0123456789abcdef0123456789abcdef01234567";
#[derive(Default)]
struct Fake {
    calls: Mutex<Vec<Vec<String>>>,
    executable: Mutex<Vec<std::path::PathBuf>>,
}
impl ProcessRunner for Fake {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            self.executable.lock().unwrap().push(spec.path);
            let args = spec.args;
            self.calls.lock().unwrap().push(args.clone());
            if args[0] == "clone" {
                let root = Path::new(args.last().unwrap());
                std::fs::create_dir_all(root.join("pkg/sub")).unwrap();
                std::fs::write(root.join("pkg/sub/noko-package.json"), "{}").unwrap();
                std::fs::create_dir(root.join(".git")).unwrap();
            }
            Ok(RunResult {
                stdout: if args.iter().any(|s| s == "rev-parse") {
                    format!("{REV}\n").into_bytes()
                } else {
                    Vec::new()
                },
                stderr: b"warning on stderr".to_vec(),
                ..RunResult::default()
            })
        })
    }
}

#[test]
fn strict_url_grammar() {
    for url in [
        "https://github.com/owner/repo",
        "https://github.com/owner/repo.git/tree/main/pkg/sub",
    ] {
        assert!(GitHubSource::parse(url).is_ok(), "{url}");
    }
    for url in [
        "http://github.com/o/r",
        "https://user@github.com/o/r",
        "https://github.com:443/o/r",
        "https://github.com/o/r?x",
        "https://github.com/o/r#x",
        "https://github.com/o/r/tree/main",
        "https://github.com/o/r/tree/main/../x",
        "https://github.com/o/r/tree/main/a%2fb",
        "https://github.com/o//r",
        "https://github.com/o/.git",
    ] {
        assert!(GitHubSource::parse(url).is_err(), "{url}");
    }
}

#[test]
fn override_precedence() {
    let tmp = tempfile::tempdir().unwrap();
    let first = tmp.path().join("first");
    let on_path = tmp.path().join("git");
    std::fs::write(&first, "").unwrap();
    std::fs::write(&on_path, "").unwrap();
    let path = Some(tmp.path().into());
    assert_eq!(
        git_executable(Some(first.clone().into()), path.clone(), tmp.path()).unwrap(),
        first.canonicalize().unwrap()
    );
    for absent in [None, Some("".into())] {
        assert_eq!(
            git_executable(absent, path.clone(), tmp.path()).unwrap(),
            on_path.canonicalize().unwrap()
        );
    }
}

#[tokio::test]
async fn pinned_sparse_checkout_argv_and_separate_stderr() {
    let tmp = tempfile::tempdir().unwrap();
    let runner = Fake::default();
    let source =
        GitHubSource::parse("https://github.com/owner/repo.git/tree/main/pkg/sub").unwrap();
    let checkout = checkout(
        &source,
        tmp.path(),
        Some(REV),
        &runner,
        Path::new("/fake/git"),
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(checkout.revision, REV);
    assert!(checkout.stderr.iter().all(|s| s == "warning on stderr"));
    assert!(
        checkout
            .package_directory
            .join("noko-package.json")
            .is_file()
    );
    let repo = checkout
        .temporary_root
        .join("repository")
        .to_string_lossy()
        .into_owned();
    let calls = runner.calls.lock().unwrap();
    assert_eq!(
        calls[0],
        [
            "clone",
            "--quiet",
            "--depth",
            "1",
            "--filter=blob:none",
            "--sparse",
            "--no-checkout",
            "https://github.com/owner/repo.git",
            &repo
        ]
    );
    assert_eq!(
        calls[1],
        [
            "-C", &repo, "fetch", "--quiet", "--depth", "1", "origin", REV
        ]
    );
    assert_eq!(
        calls[2],
        ["-C", &repo, "checkout", "--quiet", "--detach", REV]
    );
    assert_eq!(
        calls[3],
        ["-C", &repo, "sparse-checkout", "set", "--", "pkg/sub"]
    );
    assert_eq!(calls[4], ["-C", &repo, "rev-parse", "HEAD"]);
}

#[tokio::test]
async fn pinned_revision_mismatch_fails_closed() {
    let tmp = tempfile::tempdir().unwrap();
    let source = GitHubSource::parse("https://github.com/owner/repo/tree/main/pkg/sub").unwrap();
    let requested = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    assert!(
        checkout(
            &source,
            tmp.path(),
            Some(requested),
            &Fake::default(),
            Path::new("/fake/git"),
            &CancellationToken::new()
        )
        .await
        .is_err()
    );
    assert_eq!(std::fs::read_dir(tmp.path()).unwrap().count(), 0);
}

#[tokio::test]
async fn unpinned_branch_checkout_argv() {
    let tmp = tempfile::tempdir().unwrap();
    let runner = Fake::default();
    let source = GitHubSource::parse("https://github.com/owner/repo/tree/main/pkg/sub").unwrap();
    let checkout = checkout(
        &source,
        tmp.path(),
        None,
        &runner,
        Path::new("/fake/git"),
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    let repo = checkout
        .temporary_root
        .join("repository")
        .to_string_lossy()
        .into_owned();
    let calls = runner.calls.lock().unwrap();
    assert_eq!(
        calls[0],
        [
            "clone",
            "--quiet",
            "--depth",
            "1",
            "--filter=blob:none",
            "--sparse",
            "--branch",
            "main",
            "https://github.com/owner/repo.git",
            &repo
        ]
    );
    assert_eq!(calls.len(), 3);
}

#[cfg(unix)]
#[tokio::test]
async fn selected_symlink_is_rejected() {
    struct SymlinkRunner;
    impl ProcessRunner for SymlinkRunner {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                if spec.args[0] == "clone" {
                    let root = Path::new(spec.args.last().unwrap());
                    std::fs::create_dir_all(root.join("real/sub")).unwrap();
                    std::fs::write(root.join("real/sub/noko-package.json"), "{}").unwrap();
                    std::os::unix::fs::symlink("real", root.join("pkg")).unwrap();
                }
                Ok(RunResult {
                    stdout: if spec.args.iter().any(|s| s == "rev-parse") {
                        REV.as_bytes().to_vec()
                    } else {
                        Vec::new()
                    },
                    ..RunResult::default()
                })
            })
        }
    }
    let tmp = tempfile::tempdir().unwrap();
    let source = GitHubSource::parse("https://github.com/owner/repo/tree/main/pkg/sub").unwrap();
    assert!(
        checkout(
            &source,
            tmp.path(),
            None,
            &SymlinkRunner,
            Path::new("/fake/git"),
            &CancellationToken::new()
        )
        .await
        .is_err()
    );
    assert_eq!(std::fs::read_dir(tmp.path()).unwrap().count(), 0);
}

#[tokio::test]
async fn environment_checkout_rejects_missing_working_directory() {
    let temp = tempfile::tempdir().unwrap();
    let source = GitHubSource::parse("https://github.com/owner/repo").unwrap();
    assert!(
        github::checkout_from_env(
            &source,
            &temp.path().join("absent"),
            None,
            &Fake::default(),
            &github::GitEnvironment::default(),
            &CancellationToken::new()
        )
        .await
        .is_err()
    );
}

#[tokio::test]
async fn plugin_only_package_is_selected() {
    struct PluginRunner;
    impl ProcessRunner for PluginRunner {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                if spec.args[0] == "clone" {
                    let root = Path::new(spec.args.last().unwrap());
                    std::fs::create_dir_all(root.join("pkg/sub")).unwrap();
                    std::fs::write(root.join("pkg/sub/noko-plugin.toml"), "").unwrap();
                }
                Ok(RunResult {
                    stdout: if spec.args.iter().any(|s| s == "rev-parse") {
                        REV.as_bytes().to_vec()
                    } else {
                        Vec::new()
                    },
                    ..RunResult::default()
                })
            })
        }
    }
    let tmp = tempfile::tempdir().unwrap();
    let source = GitHubSource::parse("https://github.com/owner/repo/tree/main/pkg/sub").unwrap();
    let checkout = checkout(
        &source,
        tmp.path(),
        None,
        &PluginRunner,
        Path::new("/fake/git"),
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert!(
        checkout
            .package_directory
            .join("noko-plugin.toml")
            .is_file()
    );
}

#[tokio::test]
async fn checkout_uses_injected_git_override() {
    let tmp = tempfile::tempdir().unwrap();
    let selected = tmp.path().join("selected-git");
    let fallback = tmp.path().join("fallback-git");
    std::fs::write(&selected, "").unwrap();
    std::fs::write(&fallback, "").unwrap();
    let config = github::GitEnvironment {
        noko_git_executable: Some(selected.clone().into()),
        riela_git_executable: Some(fallback.into()),
        path: None,
    };
    let source = GitHubSource::parse("https://github.com/owner/repo/tree/main/pkg/sub").unwrap();
    let runner = Fake::default();
    github::checkout_from_env(
        &source,
        tmp.path(),
        None,
        &runner,
        &config,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert!(
        runner
            .executable
            .lock()
            .unwrap()
            .iter()
            .all(|path| *path == selected.canonicalize().unwrap())
    );
}

#[tokio::test]
async fn checkout_never_consults_the_riela_git_override() {
    let tmp = tempfile::tempdir().unwrap();
    let ignored = tmp.path().join("ignored-git");
    let on_path = tmp.path().join("git");
    std::fs::write(&ignored, "").unwrap();
    std::fs::write(&on_path, "").unwrap();
    let config = github::GitEnvironment {
        noko_git_executable: None,
        riela_git_executable: Some(ignored.into()),
        path: Some(tmp.path().into()),
    };
    let source = GitHubSource::parse("https://github.com/owner/repo/tree/main/pkg/sub").unwrap();
    let runner = Fake::default();
    github::checkout_from_env(
        &source,
        tmp.path(),
        None,
        &runner,
        &config,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    let used = runner.executable.lock().unwrap();
    assert!(!used.is_empty());
    assert!(
        used.iter()
            .all(|path| *path == on_path.canonicalize().unwrap())
    );
}

#[tokio::test]
async fn checkout_rejects_a_riela_only_package_root() {
    struct RielaRunner;
    impl ProcessRunner for RielaRunner {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                if spec.args[0] == "clone" {
                    let root = Path::new(spec.args.last().unwrap());
                    std::fs::create_dir_all(root.join("pkg/sub")).unwrap();
                    std::fs::write(root.join("pkg/sub/riela-package.json"), "{}").unwrap();
                    std::fs::create_dir(root.join(".git")).unwrap();
                }
                Ok(RunResult {
                    stdout: if spec.args.iter().any(|s| s == "rev-parse") {
                        REV.as_bytes().to_vec()
                    } else {
                        Vec::new()
                    },
                    ..RunResult::default()
                })
            })
        }
    }
    let tmp = tempfile::tempdir().unwrap();
    let source = GitHubSource::parse("https://github.com/owner/repo/tree/main/pkg/sub").unwrap();
    let result = checkout(
        &source,
        tmp.path(),
        None,
        &RielaRunner,
        Path::new("/fake/git"),
        &CancellationToken::new(),
    )
    .await;
    assert!(matches!(result, Err(github::GitHubError::UnsafePackage)));
}
