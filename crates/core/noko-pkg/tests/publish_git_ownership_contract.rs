#![cfg(unix)]

use noko_clock::FakeClock;
use noko_pkg::{
    github::GitEnvironment,
    integrity::inspect_package,
    publish::{
        PublishError, PublishMode, PublishRequest, PullRequestRequest, PullRequestTransport,
        publish,
    },
};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult, SystemProcessRunner};
use std::{
    fs,
    future::Future,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    pin::Pin,
    process::Command,
    sync::Mutex,
};
use tokio_util::sync::CancellationToken;

const INDEPENDENT_LEAF: &str = "packages/fixture/workflow/independent.txt";
const INDEX_ONLY: [&str; 2] = ["unrelated.txt", INDEPENDENT_LEAF];

struct Fixture {
    _temp: tempfile::TempDir,
    executable: PathBuf,
    request: PublishRequest,
}

impl Fixture {
    fn new(mode: PublishMode) -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let executable =
            noko_pkg::github::git_executable(None, None, std::env::var_os("PATH"), &root).unwrap();
        let registry = root.join("registry");
        let source = root.join("source");
        let work = root.join("work");
        for path in [&registry, &source, &work] {
            fs::create_dir(path).unwrap();
        }
        fs::write(registry.join("base.txt"), b"original repository bytes").unwrap();
        fs::create_dir(source.join("bin")).unwrap();
        fs::write(source.join("bin/run"), b"#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(source.join("bin/run"), fs::Permissions::from_mode(0o755)).unwrap();
        fs::write(
            source.join("noko-plugin.toml"),
            r#"
id = "fixture"
name = "Fixture"
version = "1.0.0"
[[actions]]
name = "run"
executable = "bin/run"
workflow_ids = ["noko/example"]
host_scopes = ["read"]
"#,
        )
        .unwrap();
        for (path, file) in [(&registry, "base.txt"), (&source, "noko-plugin.toml")] {
            git(&executable, path, &["init", "--initial-branch=main"]);
            git(
                &executable,
                path,
                &["config", "user.name", "Publication Fixture"],
            );
            git(
                &executable,
                path,
                &[
                    "config",
                    "user.email",
                    "publication-fixture@example.invalid",
                ],
            );
            git(
                &executable,
                path,
                &["config", "core.hooksPath", "/dev/null"],
            );
            // A detached maintenance run changes `.git/objects` while the
            // package is inspected below.
            git(&executable, path, &["config", "maintenance.auto", "false"]);
            git(&executable, path, &["config", "gc.auto", "0"]);
            git(&executable, path, &["add", "--", file]);
            git(
                &executable,
                path,
                &["commit", "--no-gpg-sign", "-m", "Fixture base"],
            );
        }
        let expected = inspect_package(&source).unwrap().digest().to_owned();
        Self {
            _temp: temp,
            executable,
            request: PublishRequest {
                source,
                working_directory: work,
                registry_root: registry,
                registry_id: "main".into(),
                registry_url: Some("https://github.com/example/registry".into()),
                dry_run: false,
                yes: true,
                force: false,
                mode,
                branch: "main".into(),
                trusted_digest: Some(expected),
                source_revision: None,
            },
        }
    }

    fn git(&self, args: &[&str]) -> String {
        git(&self.executable, &self.request.registry_root, args)
    }

    fn runner(&self, fail: Option<&'static str>, move_head: bool) -> LocalGit {
        LocalGit {
            registry: self.request.registry_root.clone(),
            executable: self.executable.clone(),
            fault: fail,
            move_head,
            inherit_extra_leaf: false,
            state: Mutex::new(State::default()),
        }
    }

    async fn publish(
        &self,
        runner: &LocalGit,
        pr: &FakePr,
    ) -> Result<noko_pkg::publish::PublishRecord, PublishError> {
        let environment = GitEnvironment {
            noko_git_executable: Some(self.executable.clone().into_os_string()),
            ..Default::default()
        };
        publish(
            &self.request,
            &FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap()),
            runner,
            &environment,
            pr,
            &CancellationToken::new(),
        )
        .await
    }
}

fn git(executable: &Path, root: &Path, args: &[&str]) -> String {
    git_with_index(executable, root, args, None)
}

fn git_with_index(executable: &Path, root: &Path, args: &[&str], index: Option<&Path>) -> String {
    let mut command = Command::new(executable);
    command
        .arg("-C")
        .arg(root)
        .args(args)
        .env_remove("GIT_INDEX_FILE")
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null");
    if let Some(index) = index {
        command.env("GIT_INDEX_FILE", index);
    }
    let output = command.output().unwrap();
    assert!(
        output.status.success(),
        "{args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout)
        .unwrap()
        .trim_end()
        .to_owned()
}

#[derive(Default)]
struct State {
    shared_index: Option<Vec<u8>>,
    shifted: Option<String>,
    confirmed_commit: Option<String>,
    commands: Vec<String>,
    origins: usize,
    probes: usize,
    pushes: Vec<(String, String, String)>,
}

struct LocalGit {
    registry: PathBuf,
    executable: PathBuf,
    fault: Option<&'static str>,
    move_head: bool,
    inherit_extra_leaf: bool,
    state: Mutex<State>,
}

impl LocalGit {
    fn git(&self, args: &[&str]) -> String {
        git(&self.executable, &self.registry, args)
    }
    fn advance_head(&self) -> String {
        let tree = self.git(&["rev-parse", "HEAD^{tree}"]);
        self.advance_head_with_tree(&tree)
    }

    fn advance_head_with_tree(&self, tree: &str) -> String {
        let base = self.git(&["rev-parse", "HEAD"]);
        let shifted = self.git(&[
            "commit-tree",
            tree,
            "-p",
            &base,
            "-m",
            "Independent HEAD movement",
        ]);
        self.git(&["update-ref", "refs/heads/main", &shifted, &base]);
        shifted
    }

    fn advance_head_with_unowned_leaf(&self) -> String {
        let isolated = tempfile::tempdir().unwrap();
        let path = isolated.path().join("index");
        let git =
            |args: &[&str]| git_with_index(&self.executable, &self.registry, args, Some(&path));
        git(&["read-tree", "HEAD"]);
        let blob = self.git(&["rev-parse", "HEAD:base.txt"]);
        git(&[
            "update-index",
            "--add",
            "--cacheinfo",
            &format!("100644,{blob},{INDEPENDENT_LEAF}"),
        ]);
        let tree = git(&["write-tree"]);
        assert_ne!(tree, self.git(&["rev-parse", "HEAD^{tree}"]));
        self.advance_head_with_tree(&tree)
    }
}

impl ProcessRunner for LocalGit {
    fn run<'a>(
        &'a self,
        mut spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            let verb = spec.args[2].clone();
            self.state.lock().unwrap().commands.push(verb.clone());
            match verb.as_str() {
                "remote" => {
                    let mut state = self.state.lock().unwrap();
                    state.origins += 1;
                    if state.origins == 3 && self.move_head {
                        state.shifted = Some(self.advance_head());
                    }
                    return Ok(RunResult {
                        stdout: b"https://github.com/example/registry\n".to_vec(),
                        ..Default::default()
                    });
                }
                "push" => {
                    let mut state = self.state.lock().unwrap();
                    if spec.args.iter().any(|argument| argument == "--dry-run") {
                        state.probes += 1;
                        if self.inherit_extra_leaf {
                            state.shifted = Some(self.advance_head_with_unowned_leaf());
                        }
                    } else {
                        let (source, destination) =
                            spec.args.last().unwrap().split_once(':').unwrap();
                        let resolved = self.git(&["rev-parse", source]);
                        state
                            .pushes
                            .push((source.into(), destination.into(), resolved));
                    }
                    return Ok(RunResult::default());
                }
                "add" => {
                    let private = spec
                        .env
                        .iter()
                        .find(|(key, _)| key == "GIT_INDEX_FILE")
                        .expect("private index");
                    assert_ne!(Path::new(&private.1), self.registry.join(".git/index"));
                    let blob = self.git(&["rev-parse", "HEAD:base.txt"]);
                    for path in INDEX_ONLY {
                        self.git(&[
                            "update-index",
                            "--add",
                            "--cacheinfo",
                            &format!("100644,{blob},{path}"),
                        ]);
                    }
                    self.state.lock().unwrap().shared_index =
                        Some(fs::read(self.registry.join(".git/index")).unwrap());
                }
                "read-tree" | "diff" | "ls-files" | "write-tree" | "commit-tree" | "update-ref"
                | "update-index" => {
                    assert!(spec.env.iter().any(|(key, _)| key == "GIT_INDEX_FILE"));
                }
                "rev-parse" | "status" => {}
                unexpected => panic!("unexpected Git command: {unexpected}"),
            }
            spec.env.extend([
                ("GIT_CONFIG_NOSYSTEM".into(), "1".into()),
                ("GIT_CONFIG_GLOBAL".into(), "/dev/null".into()),
            ]);
            if verb == "update-ref" && self.fault == Some("update-ref") {
                return Ok(RunResult {
                    exit_code: 1,
                    stderr: b"injected retention failure".to_vec(),
                    ..Default::default()
                });
            }
            let mut result = SystemProcessRunner.run(spec, cancel).await?;
            if verb == "commit-tree" && result.exit_code == 0 {
                self.state.lock().unwrap().confirmed_commit = Some(
                    std::str::from_utf8(&result.stdout)
                        .unwrap()
                        .trim_end()
                        .into(),
                );
            }
            if verb == "write-tree" && self.fault == Some("invalid-tree") && result.exit_code == 0 {
                result.stdout = b"invalid tree object\n".to_vec();
            }
            if Some(verb.as_str()) == self.fault && result.exit_code == 0 {
                if matches!(verb.as_str(), "add" | "write-tree") && self.move_head {
                    self.state.lock().unwrap().shifted = Some(self.advance_head());
                }
                result.exit_code = 1;
                result.stderr = b"injected failure after actual isolated Git command".to_vec();
            }
            Ok(result)
        })
    }
}

#[derive(Default)]
struct FakePr(Mutex<Vec<String>>);

impl PullRequestTransport for FakePr {
    fn create<'a>(
        &'a self,
        request: &'a PullRequestRequest,
    ) -> Pin<Box<dyn Future<Output = Result<String, PublishError>> + Send + 'a>> {
        self.0.lock().unwrap().push(request.branch.clone());
        Box::pin(async { Ok("https://example.invalid/pr/1".into()) })
    }
}

#[tokio::test]
async fn failed_private_add_or_commit_keeps_exact_shared_index_and_unrelated_entries() {
    for (boundary, move_head) in [("add", false), ("add", true), ("commit-tree", false)] {
        let f = Fixture::new(PublishMode::Direct);
        let initial_head = f.git(&["rev-parse", "HEAD"]);
        let runner = f.runner(Some(boundary), move_head);
        let result = f.publish(&runner, &FakePr::default()).await.unwrap_err();
        assert!(
            match boundary {
                "add" if move_head => matches!(result, PublishError::AddUncertain(_)),
                "add" => matches!(result, PublishError::BeforeAdd(_)),
                _ => matches!(result, PublishError::CommitUncertain { .. }),
            },
            "{result:?}"
        );
        let state = runner.state.lock().unwrap();
        assert_eq!(
            fs::read(f.request.registry_root.join(".git/index")).unwrap(),
            *state.shared_index.as_ref().unwrap()
        );
        assert_eq!(
            f.git(&["diff", "--cached", "--name-only"]),
            INDEX_ONLY
                .join("\n")
                .split('\n')
                .rev()
                .collect::<Vec<_>>()
                .join("\n")
        );
        assert_eq!(
            f.git(&["rev-parse", "HEAD"]),
            state.shifted.as_deref().unwrap_or(&initial_head)
        );
        assert_eq!(
            f.request
                .registry_root
                .join("registry/fixture.json")
                .exists(),
            move_head || boundary == "commit-tree"
        );
        assert!(state.pushes.is_empty());
    }
}

#[tokio::test]
async fn private_git_index_rejects_clean_conversion_of_admitted_package_bytes() {
    let mut f = Fixture::new(PublishMode::Direct);
    fs::write(f.request.source.join("bin/run"), b"#!/bin/sh\r\nexit 0\r\n").unwrap();
    f.request.trusted_digest = Some(
        inspect_package(&f.request.source)
            .unwrap()
            .digest()
            .to_owned(),
    );
    f.git(&["config", "core.autocrlf", "true"]);
    let head = f.git(&["rev-parse", "HEAD"]);
    let runner = f.runner(None, false);
    let error = f.publish(&runner, &FakePr::default()).await.unwrap_err();
    assert!(matches!(error, PublishError::BeforeAdd(_)), "{error:?}");
    let state = runner.state.lock().unwrap();
    assert!(state.pushes.is_empty());
    assert_eq!(f.git(&["rev-parse", "HEAD"]), head);
    assert_eq!(
        fs::read(f.request.registry_root.join(".git/index")).unwrap(),
        *state.shared_index.as_ref().unwrap()
    );
    assert!(
        !f.request
            .registry_root
            .join("registry/fixture.json")
            .exists()
    );
}

#[tokio::test]
async fn direct_and_pr_push_the_exact_verified_commit_after_head_moves() {
    for mode in [PublishMode::Direct, PublishMode::PullRequest] {
        let f = Fixture::new(mode);
        let base = f.git(&["rev-parse", "HEAD"]);
        f.git(&["config", "core.hooksPath", ".git/hooks"]);
        let hook = f.request.registry_root.join(".git/hooks/pre-commit");
        fs::write(
            &hook,
            b"#!/bin/sh\nprintf '%s' called > ./pre-commit-ran\nexit 1\n",
        )
        .unwrap();
        fs::set_permissions(&hook, fs::Permissions::from_mode(0o700)).unwrap();
        let runner = f.runner(None, true);
        let pr = FakePr::default();
        let result = f.publish(&runner, &pr).await.unwrap();
        assert!(!f.request.registry_root.join("pre-commit-ran").exists());
        let commit = result.commit_sha.unwrap();
        let state = runner.state.lock().unwrap();
        assert_eq!(
            f.git(&["rev-parse", "HEAD"]),
            *state.shifted.as_ref().unwrap()
        );
        assert_ne!(commit, *state.shifted.as_ref().unwrap());
        assert_eq!(f.git(&["rev-parse", &format!("{commit}^")]), base);
        assert_eq!(
            f.git(&["rev-parse", &format!("refs/noko/publish/{commit}")]),
            commit
        );
        assert_eq!(
            f.git(&["diff-tree", "--name-only", "--no-commit-id", "-r", &commit]),
            "packages/fixture/workflow/bin/run\npackages/fixture/workflow/noko-plugin.toml\nregistry-index.json\nregistry/fixture.json"
        );
        assert_eq!(
            fs::read(f.request.registry_root.join(".git/index")).unwrap(),
            *state.shared_index.as_ref().unwrap()
        );
        let branch = if mode == PublishMode::Direct {
            "main"
        } else {
            "noko/publish-fixture"
        };
        assert_eq!(
            state.pushes,
            [(commit.clone(), format!("refs/heads/{branch}"), commit)]
        );
        assert_eq!(state.probes, usize::from(mode == PublishMode::Direct));
        assert_eq!(result.pr_url.is_some(), mode == PublishMode::PullRequest);
        assert_eq!(
            pr.0.lock().unwrap().len(),
            usize::from(mode == PublishMode::PullRequest)
        );
    }
}

#[tokio::test]
async fn force_update_stages_only_the_old_file_and_new_leaf_when_the_type_changes() {
    let mut f = Fixture::new(PublishMode::Direct);
    let source = &f.request.source;
    fs::write(source.join("change"), b"old tracked file").unwrap();
    f.request.trusted_digest = Some(inspect_package(source).unwrap().digest().to_owned());
    let initial = f
        .publish(&f.runner(None, false), &FakePr::default())
        .await
        .unwrap()
        .commit_sha
        .unwrap();
    // Simulate a local registry already synchronized to the preceding publication.
    f.git(&["reset", "--mixed", &initial]);
    assert!(f.git(&["status", "--porcelain"]).is_empty());
    fs::remove_file(source.join("change")).unwrap();
    fs::create_dir(source.join("change")).unwrap();
    fs::write(source.join("change/leaf"), b"new tracked file").unwrap();
    f.request.trusted_digest = Some(inspect_package(source).unwrap().digest().to_owned());
    f.request.force = true;
    let runner = f.runner(None, false);
    let outcome = f.publish(&runner, &FakePr::default()).await.unwrap();
    let commit = outcome.commit_sha.unwrap();
    let changes = f.git(&[
        "diff-tree",
        "--no-renames",
        "--name-status",
        "--no-commit-id",
        "-r",
        &commit,
    ]);
    assert!(
        changes
            .lines()
            .any(|line| line == "D\tpackages/fixture/workflow/change")
    );
    assert!(
        changes
            .lines()
            .any(|line| line == "A\tpackages/fixture/workflow/change/leaf")
    );
    assert!(!changes.lines().any(|line| line.contains("independent.txt")));
}

#[tokio::test]
async fn inherited_unowned_package_leaf_is_rejected_even_when_unchanged_from_base() {
    let f = Fixture::new(PublishMode::Direct);
    let base = f.git(&["rev-parse", "HEAD"]);
    let mut runner = f.runner(None, false);
    runner.inherit_extra_leaf = true;
    let error = f.publish(&runner, &FakePr::default()).await.unwrap_err();
    assert!(matches!(error, PublishError::BeforeAdd(_)), "{error:?}");
    let state = runner.state.lock().unwrap();
    let shifted = state.shifted.as_deref().unwrap();
    assert_ne!(shifted, base);
    assert_eq!(f.git(&["rev-parse", "HEAD"]), shifted);
    assert_eq!(
        f.git(&["diff-tree", "--name-only", "--no-commit-id", "-r", shifted]),
        INDEPENDENT_LEAF
    );
    assert_eq!(
        fs::read(f.request.registry_root.join(".git/index")).unwrap(),
        *state.shared_index.as_ref().unwrap()
    );
    assert!(
        !f.request
            .registry_root
            .join("registry/fixture.json")
            .exists()
    );
    assert!(!f.request.registry_root.join(INDEPENDENT_LEAF).exists());
    assert!(
        !state
            .commands
            .iter()
            .any(|verb| matches!(verb.as_str(), "write-tree" | "commit-tree"))
    );
    assert!(state.pushes.is_empty());
}

#[tokio::test]
async fn write_tree_failure_rolls_back_only_with_a_stable_base_and_ownership() {
    for (failure, move_head) in [
        ("write-tree", false),
        ("invalid-tree", false),
        ("write-tree", true),
    ] {
        let f = Fixture::new(PublishMode::Direct);
        let base = f.git(&["rev-parse", "HEAD"]);
        let runner = f.runner(Some(failure), move_head);
        let error = f.publish(&runner, &FakePr::default()).await.unwrap_err();
        assert!(
            if move_head {
                matches!(error, PublishError::AddUncertain(_))
            } else {
                matches!(error, PublishError::BeforeAdd(_))
            },
            "{error:?}"
        );
        let state = runner.state.lock().unwrap();
        assert_eq!(
            f.git(&["rev-parse", "HEAD"]),
            state.shifted.as_deref().unwrap_or(&base)
        );
        assert_eq!(
            fs::read(f.request.registry_root.join(".git/index")).unwrap(),
            *state.shared_index.as_ref().unwrap()
        );
        for path in [
            "registry/fixture.json",
            "registry-index.json",
            "packages/fixture",
        ] {
            assert_eq!(f.request.registry_root.join(path).exists(), move_head);
        }
        assert_eq!(
            f.request
                .working_directory
                .join(".noko/package-registry/fixture.json")
                .exists(),
            move_head
        );
        assert!(state.confirmed_commit.is_none() && state.pushes.is_empty());
    }
}

#[tokio::test]
async fn failed_retention_reports_confirmed_commit_without_pushing_or_rolling_back() {
    let f = Fixture::new(PublishMode::PullRequest);
    let base = f.git(&["rev-parse", "HEAD"]);
    let runner = f.runner(Some("update-ref"), false);
    let pr = FakePr::default();
    let error = f.publish(&runner, &pr).await.unwrap_err();
    let state = runner.state.lock().unwrap();
    let sha = state.confirmed_commit.as_deref().unwrap();
    assert!(
        matches!(
            error,
            PublishError::CommitRetentionFailed { ref branch, ref commit_sha, .. }
                if branch == "noko/publish-fixture" && commit_sha == sha
        ),
        "{error:?}"
    );
    assert_eq!(f.git(&["cat-file", "-t", sha]), "commit");
    assert_eq!(f.git(&["rev-parse", &format!("{sha}^")]), base);
    assert_eq!(f.git(&["rev-parse", "HEAD"]), base);
    assert!(f.git(&["for-each-ref", "refs/noko/publish"]).is_empty());
    assert_eq!(
        fs::read(f.request.registry_root.join(".git/index")).unwrap(),
        *state.shared_index.as_ref().unwrap()
    );
    assert!(
        f.request
            .registry_root
            .join("registry/fixture.json")
            .exists()
    );
    assert!(f.request.registry_root.join("packages/fixture").exists());
    assert!(state.pushes.is_empty() && pr.0.lock().unwrap().is_empty());
}
