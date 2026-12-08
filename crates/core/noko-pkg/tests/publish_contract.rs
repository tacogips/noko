#![cfg(unix)]

use noko_clock::FakeClock;
use noko_pkg::{
    github::GitEnvironment,
    index::package_filesystem_key,
    integrity::inspect_package,
    publish::{
        PublishError, PublishMode, PublishRequest, PullRequestRequest, PullRequestTransport,
        publish,
    },
};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use std::{future::Future, os::unix::fs::PermissionsExt, path::Path, pin::Pin};
use tokio_util::sync::CancellationToken;

const REVISION: &str = "0123456789abcdef0123456789abcdef01234567";

struct NoTransport;
impl ProcessRunner for NoTransport {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        panic!("dry run must not invoke a process")
    }
}
impl PullRequestTransport for NoTransport {
    fn create<'a>(
        &'a self,
        _: &'a PullRequestRequest,
    ) -> Pin<Box<dyn Future<Output = Result<String, PublishError>> + Send + 'a>> {
        panic!("dry run must not create a pull request")
    }
}

fn plugin(root: &Path) -> String {
    std::fs::create_dir_all(root.join("bin")).unwrap();
    std::fs::write(
        root.join("noko-plugin.toml"),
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
    let action = root.join("bin/run");
    std::fs::write(&action, b"#!/bin/sh\nexit 0\n").unwrap();
    std::fs::set_permissions(action, std::fs::Permissions::from_mode(0o755)).unwrap();
    inspect_package(root).unwrap().digest().to_owned()
}

fn request(root: &Path, digest: String) -> PublishRequest {
    PublishRequest {
        source: root.join("source"),
        working_directory: root.join("work"),
        registry_root: root.join("registry"),
        registry_id: "main".into(),
        registry_url: Some("https://github.com/example/registry".into()),
        dry_run: true,
        yes: false,
        force: false,
        mode: PublishMode::Direct,
        branch: "main".into(),
        trusted_digest: Some(digest),
        source_revision: Some(REVISION.into()),
    }
}

#[tokio::test]
async fn dry_run_returns_plugin_record_without_mutating_registry_or_workdir() {
    let temp = tempfile::tempdir().unwrap();
    let canonical_root = std::fs::canonicalize(temp.path()).unwrap();
    let root = canonical_root.as_path();
    let digest = plugin(&root.join("source"));
    std::fs::create_dir(root.join("work")).unwrap();
    std::fs::create_dir_all(root.join("registry/packages/existing")).unwrap();
    std::fs::write(
        root.join("registry/packages/existing/sentinel"),
        b"unchanged",
    )
    .unwrap();
    std::fs::write(root.join("registry/registry-index.json"), b"original index").unwrap();
    let timestamp = "2020-01-02T03:04:05Z".parse().unwrap();
    let record = publish(
        &request(root, digest.clone()),
        &FakeClock::new(timestamp),
        &NoTransport,
        &GitEnvironment::default(),
        &NoTransport,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert!(record.dry_run);
    assert_eq!(record.timestamp, timestamp);
    assert_eq!(record.publication.package_name, "fixture");
    assert_eq!(record.publication.registry_id, "main");
    assert_eq!(
        record.publication.source_path,
        format!("packages/{}", package_filesystem_key("fixture"))
    );
    assert_eq!(record.publication.checksum, digest);
    assert_eq!(record.projections.len(), 5);
    let cache: serde_json::Value =
        serde_json::from_slice(&record.projections["package-cache/fixture.json"]).unwrap();
    assert!(cache.get("backends").is_none());
    let projected: serde_json::Value =
        serde_json::from_slice(&record.projections["package-locks/fixture.json"]).unwrap();
    assert_eq!(projected["checksum"], digest);
    assert_eq!(projected["registry"], "main");
    assert_eq!(record.projections["skills/fixture/SKILL.md"], b"# fixture\n\nSwift-projected workflow package skill for deterministic local package execution.");
    assert_eq!(
        std::fs::read(root.join("registry/registry-index.json")).unwrap(),
        b"original index"
    );
    assert_eq!(
        std::fs::read(root.join("registry/packages/existing/sentinel")).unwrap(),
        b"unchanged"
    );
    assert_eq!(std::fs::read_dir(root.join("registry")).unwrap().count(), 2);
    assert_eq!(
        std::fs::read_dir(root.join("registry/packages"))
            .unwrap()
            .count(),
        1
    );
    assert_eq!(std::fs::read_dir(root.join("work")).unwrap().count(), 0);
    assert!(!root.join("source/noko-package.json").exists());
}

#[tokio::test]
async fn stale_digest_and_invalid_source_revision_are_rejected_without_mutation() {
    let temp = tempfile::tempdir().unwrap();
    let canonical_root = std::fs::canonicalize(temp.path()).unwrap();
    let root = canonical_root.as_path();
    let digest = plugin(&root.join("source"));
    std::fs::create_dir(root.join("work")).unwrap();
    std::fs::create_dir(root.join("registry")).unwrap();
    let clock = FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap());
    let mut input = request(root, digest);
    std::fs::write(root.join("source/bin/run"), b"changed").unwrap();
    assert!(
        publish(
            &input,
            &clock,
            &NoTransport,
            &GitEnvironment::default(),
            &NoTransport,
            &CancellationToken::new()
        )
        .await
        .is_err()
    );
    input.trusted_digest = Some(
        inspect_package(&root.join("source"))
            .unwrap()
            .digest()
            .to_owned(),
    );
    input.source_revision = Some("BAD".into());
    assert!(
        publish(
            &input,
            &clock,
            &NoTransport,
            &GitEnvironment::default(),
            &NoTransport,
            &CancellationToken::new()
        )
        .await
        .is_err()
    );
    assert_eq!(std::fs::read_dir(root.join("registry")).unwrap().count(), 0);
    assert_eq!(std::fs::read_dir(root.join("work")).unwrap().count(), 0);
}

#[derive(Default)]
struct FakeGit(std::sync::Mutex<Vec<Vec<String>>>);

struct FailingGit(&'static str);
impl ProcessRunner for FailingGit {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        let verb = spec.args[2].as_str();
        if self.0 == "late" && verb == "push" && !spec.args.iter().any(|arg| arg == "--dry-run") {
            let projection = Path::new(&spec.args[1])
                .parent()
                .unwrap()
                .join("work/.noko/package-registry/fixture.json");
            std::fs::remove_file(&projection).unwrap();
            std::fs::create_dir(&projection).unwrap();
        }
        let fail = verb == self.0 && !spec.args.iter().any(|arg| arg == "--dry-run");
        let stdout = fake_git_stdout(&spec);
        Box::pin(async move {
            Ok(RunResult {
                stdout_retained_bytes: stdout.len() as u64,
                stdout,
                stderr: Vec::new(),
                exit_code: i32::from(fail),
                signaled: false,
                stdout_invalid_utf8: false,
                truncated: false,
                survivors: 0,
            })
        })
    }
}

fn fake_git_stdout(spec: &CommandSpec) -> Vec<u8> {
    use std::fmt::Write;
    match spec.args[2].as_str() {
        "rev-parse" | "write-tree" | "commit-tree" => format!("{REVISION}\n").into_bytes(),
        "remote" => b"https://github.com/example/registry\n".to_vec(),
        "diff" => b"registry-index.json\0".to_vec(),
        "ls-files" => {
            let root = Path::new(&spec.args[1]);
            let mut result = String::new();
            for relative in [
                "packages/fixture/workflow/bin/run",
                "packages/fixture/workflow/noko-plugin.toml",
                "registry/fixture.json",
                "registry-index.json",
            ] {
                let path = root.join(relative);
                let data = std::fs::read(&path).unwrap();
                let mut hash = ring::digest::Context::new(&ring::digest::SHA1_FOR_LEGACY_USE_ONLY);
                hash.update(format!("blob {}\0", data.len()).as_bytes());
                hash.update(&data);
                let mode = if std::fs::metadata(path).unwrap().permissions().mode() & 0o100 == 0 {
                    "100644"
                } else {
                    "100755"
                };
                write!(result, "{mode} ").unwrap();
                for byte in hash.finish().as_ref() {
                    write!(result, "{byte:02x}").unwrap();
                }
                write!(result, " 0\t{relative}\0").unwrap();
            }
            result.into_bytes()
        }
        _ => Vec::new(),
    }
}

struct FailingPr;
impl PullRequestTransport for FailingPr {
    fn create<'a>(
        &'a self,
        _: &'a PullRequestRequest,
    ) -> Pin<Box<dyn Future<Output = Result<String, PublishError>> + Send + 'a>> {
        Box::pin(async { Err(PublishError::InvalidBranch) })
    }
}

#[tokio::test]
async fn private_index_seed_failure_restores_previous_publication() {
    let temp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(temp.path()).unwrap();
    let digest = plugin(&root.join("source"));
    std::fs::create_dir(root.join("work")).unwrap();
    std::fs::create_dir(root.join("registry")).unwrap();
    let clock = FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap());
    let mut input = request(&root, digest);
    input.dry_run = false;
    input.yes = true;
    let previous = publish(
        &input,
        &clock,
        &NoTransport,
        &GitEnvironment::default(),
        &NoTransport,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    let index = std::fs::read(root.join("registry/registry-index.json")).unwrap();
    let record = std::fs::read(root.join("registry/registry/fixture.json")).unwrap();
    let tree = std::fs::read(root.join("registry/packages/fixture/workflow/bin/run")).unwrap();
    std::fs::create_dir(root.join("registry/.git")).unwrap();
    let executable = root.join("fake-git");
    std::fs::write(&executable, b"fake").unwrap();
    let environment = GitEnvironment {
        noko_git_executable: Some(executable.into_os_string()),
        ..Default::default()
    };
    input.force = true;
    input.mode = PublishMode::PullRequest;
    let error = publish(
        &input,
        &clock,
        &FailingGit("read-tree"),
        &environment,
        &FailingPr,
        &CancellationToken::new(),
    )
    .await
    .unwrap_err();
    assert!(matches!(error, PublishError::BeforeAdd(_)));
    assert_eq!(
        std::fs::read(root.join("registry/registry-index.json")).unwrap(),
        index
    );
    assert_eq!(
        std::fs::read(root.join("registry/registry/fixture.json")).unwrap(),
        record
    );
    assert_eq!(
        std::fs::read(root.join("registry/packages/fixture/workflow/bin/run")).unwrap(),
        tree
    );
    for (path, bytes) in previous.projections {
        assert_eq!(
            std::fs::read(root.join("work/.noko").join(path)).unwrap(),
            bytes
        );
    }
}

#[tokio::test]
async fn failed_add_restores_previous_publication() {
    let temp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(temp.path()).unwrap();
    let digest = plugin(&root.join("source"));
    std::fs::create_dir(root.join("work")).unwrap();
    std::fs::create_dir(root.join("registry")).unwrap();
    let clock = FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap());
    let mut input = request(&root, digest);
    input.dry_run = false;
    input.yes = true;
    let previous = publish(
        &input,
        &clock,
        &NoTransport,
        &GitEnvironment::default(),
        &NoTransport,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    let index = std::fs::read(root.join("registry/registry-index.json")).unwrap();
    let record = std::fs::read(root.join("registry/registry/fixture.json")).unwrap();
    let tree = std::fs::read(root.join("registry/packages/fixture/workflow/bin/run")).unwrap();
    std::fs::create_dir(root.join("registry/.git")).unwrap();
    let executable = root.join("fake-git");
    std::fs::write(&executable, b"fake").unwrap();
    let environment = GitEnvironment {
        noko_git_executable: Some(executable.into_os_string()),
        ..Default::default()
    };
    input.force = true;
    input.mode = PublishMode::PullRequest;
    let error = publish(
        &input,
        &clock,
        &FailingGit("add"),
        &environment,
        &FailingPr,
        &CancellationToken::new(),
    )
    .await
    .unwrap_err();
    assert!(matches!(error, PublishError::BeforeAdd(_)));
    assert_eq!(
        std::fs::read(root.join("registry/registry-index.json")).unwrap(),
        index
    );
    assert_eq!(
        std::fs::read(root.join("registry/registry/fixture.json")).unwrap(),
        record
    );
    assert_eq!(
        std::fs::read(root.join("registry/packages/fixture/workflow/bin/run")).unwrap(),
        tree
    );
    for (path, bytes) in previous.projections {
        assert_eq!(
            std::fs::read(root.join("work/.noko").join(path)).unwrap(),
            bytes
        );
    }
}

#[tokio::test]
async fn private_index_seed_failure_removes_created_empty_directories() {
    let temp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(temp.path()).unwrap();
    let digest = plugin(&root.join("source"));
    std::fs::create_dir(root.join("work")).unwrap();
    std::fs::create_dir_all(root.join("registry/.git")).unwrap();
    let executable = root.join("fake-git");
    std::fs::write(&executable, b"fake").unwrap();
    let environment = GitEnvironment {
        noko_git_executable: Some(executable.into_os_string()),
        ..Default::default()
    };
    let mut input = request(&root, digest);
    input.dry_run = false;
    input.yes = true;
    input.mode = PublishMode::PullRequest;
    let clock = FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap());
    let error = publish(
        &input,
        &clock,
        &FailingGit("read-tree"),
        &environment,
        &FailingPr,
        &CancellationToken::new(),
    )
    .await
    .unwrap_err();
    assert!(matches!(error, PublishError::BeforeAdd(_)));
    assert!(!root.join("registry/packages").exists());
    assert!(!root.join("registry/registry").exists());
    assert!(root.join("registry/.git/.packages.lock").exists());
    assert!(root.join("work/.noko/.packages.lock").exists());
    assert!(!root.join("work/.noko/skills").exists());
}

#[tokio::test]
async fn transport_failures_report_confirmed_state() {
    for failure in ["commit-tree", "push", "pr"] {
        let temp = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(temp.path()).unwrap();
        let digest = plugin(&root.join("source"));
        std::fs::create_dir(root.join("work")).unwrap();
        std::fs::create_dir_all(root.join("registry/.git")).unwrap();
        let executable = root.join("fake-git");
        std::fs::write(&executable, b"fake").unwrap();
        let environment = GitEnvironment {
            noko_git_executable: Some(executable.into_os_string()),
            ..Default::default()
        };
        let mut input = request(&root, digest.clone());
        input.dry_run = false;
        input.yes = true;
        if failure == "pr" {
            input.mode = PublishMode::PullRequest;
        }
        let result = publish(
            &input,
            &FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap()),
            &FailingGit(failure),
            &environment,
            &FailingPr,
            &CancellationToken::new(),
        )
        .await
        .unwrap_err();
        match (failure, result) {
            ("commit-tree", PublishError::CommitUncertain { branch, .. }) => {
                assert_eq!(branch, "main")
            }
            (
                "push",
                PublishError::PushUncertain {
                    branch, commit_sha, ..
                },
            ) => {
                assert_eq!(branch, "main");
                assert_eq!(commit_sha, REVISION);
            }
            (
                "pr",
                PublishError::PullRequestFailed {
                    branch, commit_sha, ..
                },
            ) => {
                assert_eq!(branch, "noko/publish-fixture");
                assert_eq!(commit_sha, REVISION);
            }
            (_, error) => panic!("unexpected error: {error:?}"),
        }
        let record: noko_pkg::index::PublicationRecord = serde_json::from_slice(
            &std::fs::read(root.join("registry/registry/fixture.json")).unwrap(),
        )
        .unwrap();
        assert_eq!(record.checksum, digest);
        assert!(
            root.join("registry/packages/fixture/workflow/noko-plugin.toml")
                .is_file()
        );
    }
}
impl ProcessRunner for FakeGit {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        self.0.lock().unwrap().push(spec.args.clone());
        let stdout = fake_git_stdout(&spec);
        Box::pin(async move {
            Ok(RunResult {
                stdout_retained_bytes: stdout.len() as u64,
                stdout,
                stderr: b"diagnostic only".to_vec(),
                exit_code: 0,
                signaled: false,
                stdout_invalid_utf8: false,
                truncated: false,
                survivors: 0,
            })
        })
    }
}

#[tokio::test]
async fn direct_publication_writes_plugin_record_and_uses_injected_git() {
    let temp = tempfile::tempdir().unwrap();
    let canonical_root = std::fs::canonicalize(temp.path()).unwrap();
    let root = canonical_root.as_path();
    let digest = plugin(&root.join("source"));
    std::fs::create_dir(root.join("work")).unwrap();
    std::fs::create_dir_all(root.join("registry/packages")).unwrap();
    std::fs::create_dir_all(root.join("registry/registry")).unwrap();
    std::fs::create_dir(root.join("registry/.git")).unwrap();
    let executable = root.join("fake-git");
    std::fs::write(&executable, b"fake").unwrap();
    let environment = GitEnvironment {
        noko_git_executable: Some(executable.into_os_string()),
        ..Default::default()
    };
    let git = FakeGit::default();
    let mut input = request(root, digest.clone());
    input.dry_run = false;
    input.yes = true;
    let clock = FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap());
    let result = publish(
        &input,
        &clock,
        &git,
        &environment,
        &NoTransport,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(result.git_revision.as_deref(), Some(REVISION));
    assert!(root.join("registry/.git/.packages.lock").is_file());
    assert!(!root.join("registry/packages/.packages.lock").exists());
    let record: noko_pkg::index::PublicationRecord = serde_json::from_slice(
        &std::fs::read(root.join("registry/registry/fixture.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(record.checksum, digest);
    assert_eq!(record.source_path, "packages/fixture");
    assert!(
        root.join("registry/packages/fixture/workflow/noko-plugin.toml")
            .is_file()
    );
    let calls = git.0.lock().unwrap();
    let verbs: Vec<&str> = calls.iter().map(|args| args[2].as_str()).collect();
    assert_eq!(
        verbs,
        [
            "rev-parse",
            "remote",
            "remote",
            "status",
            "push",
            "rev-parse",
            "read-tree",
            "add",
            "diff",
            "ls-files",
            "write-tree",
            "commit-tree",
            "update-ref",
            "remote",
            "remote",
            "push"
        ]
    );
    assert_eq!(
        &calls[4][3..],
        ["--dry-run", "--no-verify", "origin", "HEAD:main"]
    );
}

#[tokio::test]
async fn local_publication_rolls_back_when_index_generation_fails() {
    let temp = tempfile::tempdir().unwrap();
    let canonical_root = std::fs::canonicalize(temp.path()).unwrap();
    let root = canonical_root.as_path();
    let digest = plugin(&root.join("source"));
    std::fs::create_dir(root.join("work")).unwrap();
    std::fs::create_dir_all(root.join("registry/packages/broken")).unwrap();
    std::fs::create_dir(root.join("registry/registry")).unwrap();
    std::fs::write(
        root.join("registry/packages/broken/noko-plugin.toml"),
        b"not valid",
    )
    .unwrap();
    std::fs::write(root.join("registry/registry-index.json"), b"previous index").unwrap();
    let mut input = request(root, digest);
    input.dry_run = false;
    input.yes = true;
    let clock = FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap());
    assert!(
        publish(
            &input,
            &clock,
            &NoTransport,
            &GitEnvironment::default(),
            &NoTransport,
            &CancellationToken::new()
        )
        .await
        .is_err()
    );
    assert!(!root.join("registry/packages/fixture").exists());
    assert!(!root.join("registry/registry/fixture.json").exists());
    assert_eq!(
        std::fs::read(root.join("registry/registry-index.json")).unwrap(),
        b"previous index"
    );
}

#[derive(Default)]
struct FakePullRequest(std::sync::Mutex<Vec<PullRequestRequest>>);
impl PullRequestTransport for FakePullRequest {
    fn create<'a>(
        &'a self,
        request: &'a PullRequestRequest,
    ) -> Pin<Box<dyn Future<Output = Result<String, PublishError>> + Send + 'a>> {
        self.0.lock().unwrap().push(request.clone());
        Box::pin(async { Ok("https://example.invalid/pull/1".into()) })
    }
}

#[tokio::test]
async fn local_publication_writes_checked_plugin_tree() {
    let temp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(temp.path()).unwrap();
    let digest = plugin(&root.join("source"));
    std::fs::create_dir(root.join("work")).unwrap();
    std::fs::create_dir(root.join("registry")).unwrap();
    let mut input = request(&root, digest.clone());
    input.dry_run = false;
    input.yes = true;
    let clock = FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap());
    let result = publish(
        &input,
        &clock,
        &NoTransport,
        &GitEnvironment::default(),
        &NoTransport,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(result.publication.checksum, digest);
    for (path, bytes) in &result.projections {
        assert_eq!(
            &std::fs::read(root.join("work/.noko").join(path)).unwrap(),
            bytes
        );
    }
    assert_eq!(
        inspect_package(&root.join("registry/packages/fixture/workflow"))
            .unwrap()
            .digest(),
        digest
    );
    assert!(root.join("registry/.packages.lock").is_file());
}

#[tokio::test]
async fn pull_request_publication_uses_injected_transport() {
    let temp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(temp.path()).unwrap();
    let digest = plugin(&root.join("source"));
    std::fs::create_dir(root.join("work")).unwrap();
    std::fs::create_dir_all(root.join("registry/.git")).unwrap();
    let executable = root.join("fake-git");
    std::fs::write(&executable, b"fake").unwrap();
    let environment = GitEnvironment {
        noko_git_executable: Some(executable.into_os_string()),
        ..Default::default()
    };
    let git = FakeGit::default();
    let pr = FakePullRequest::default();
    let mut input = request(&root, digest);
    input.dry_run = false;
    input.yes = true;
    input.mode = PublishMode::PullRequest;
    let clock = FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap());
    publish(
        &input,
        &clock,
        &git,
        &environment,
        &pr,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    let calls = git.0.lock().unwrap();
    let verbs: Vec<&str> = calls.iter().map(|args| args[2].as_str()).collect();
    assert_eq!(
        verbs,
        [
            "rev-parse",
            "remote",
            "remote",
            "status",
            "rev-parse",
            "read-tree",
            "add",
            "diff",
            "ls-files",
            "write-tree",
            "commit-tree",
            "update-ref",
            "remote",
            "remote",
            "push"
        ]
    );
    assert_eq!(
        &calls.last().unwrap()[3..],
        [
            "origin",
            &format!("{REVISION}:refs/heads/noko/publish-fixture")
        ]
    );
    let requests = pr.0.lock().unwrap();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].branch, "noko/publish-fixture");
    assert_eq!(requests[0].base, "main");
    let projected: serde_json::Value = serde_json::from_slice(
        &std::fs::read(root.join("work/.noko/package-registry/fixture.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(projected["commitSha"], REVISION);
    assert_eq!(projected["prUrl"], "https://example.invalid/pull/1");
}

#[tokio::test]
async fn projection_collision_preserves_existing_record_and_registry_index() {
    let temp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(temp.path()).unwrap();
    let digest = plugin(&root.join("source"));
    std::fs::create_dir_all(root.join("work/.noko/package-locks")).unwrap();
    std::fs::write(
        root.join("work/.noko/package-locks/fixture.json"),
        b"previous",
    )
    .unwrap();
    std::fs::create_dir_all(root.join("registry/packages")).unwrap();
    std::fs::create_dir(root.join("registry/registry")).unwrap();
    std::fs::write(root.join("registry/registry-index.json"), b"previous index").unwrap();
    let mut input = request(&root, digest);
    input.dry_run = false;
    input.yes = true;
    let clock = FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap());
    assert!(
        publish(
            &input,
            &clock,
            &NoTransport,
            &GitEnvironment::default(),
            &NoTransport,
            &CancellationToken::new()
        )
        .await
        .is_err()
    );
    assert_eq!(
        std::fs::read(root.join("work/.noko/package-locks/fixture.json")).unwrap(),
        b"previous"
    );
    assert_eq!(
        std::fs::read(root.join("registry/registry-index.json")).unwrap(),
        b"previous index"
    );
    assert!(!root.join("work/.noko/package-cache/fixture.json").exists());
    assert!(!root.join("registry/packages/fixture").exists());
    assert!(!root.join("registry/registry/fixture.json").exists());
}

#[tokio::test]
async fn dry_run_projects_backend_from_resolved_node_payload() {
    let temp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(temp.path()).unwrap();
    let source = root.join("source");
    std::fs::create_dir_all(source.join("flows/example")).unwrap();
    let manifest = |digest: &str| {
        serde_json::json!({
            "name":"fixture", "version":"1.0.0", "workflowDirectory":"flows", "workflows":["example"],
            "integrity": {"algorithm":"sha256", "format":"noko-pkg-sha256-v1", "digest":digest}
        })
    };
    std::fs::write(
        source.join("noko-package.json"),
        serde_json::to_vec(&manifest(&format!("sha256:{}", "0".repeat(64)))).unwrap(),
    )
    .unwrap();
    std::fs::write(
        source.join("flows/example/workflow.json"),
        br#"{"id":"example","nodeRegistry":[{"id":"aa","nodeFile":"node.json"}],"loop":{"notifications":{"channels":[{"type":"command"}]}}}"#,
    )
    .unwrap();
    std::fs::write(
        source.join("flows/example/node.json"),
        br#"{"nodeType":"agent","executionBackend":"codex-agent"}"#,
    )
    .unwrap();
    std::fs::create_dir(root.join("work")).unwrap();
    std::fs::create_dir(root.join("registry")).unwrap();
    let digest = inspect_package(&source).unwrap().digest().to_owned();
    std::fs::write(
        source.join("noko-package.json"),
        serde_json::to_vec(&manifest(&digest)).unwrap(),
    )
    .unwrap();
    let clock = FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap());
    let result = publish(
        &request(&root, digest),
        &clock,
        &NoTransport,
        &GitEnvironment::default(),
        &NoTransport,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    let projected: serde_json::Value =
        serde_json::from_slice(&result.projections["package-registry/fixture.json"]).unwrap();
    assert_eq!(projected["backends"], serde_json::json!(["codex-agent"]));
    let summary: serde_json::Value =
        serde_json::from_slice(&result.projections["package-cache/fixture.json"]).unwrap();
    assert_eq!(summary["tags"], serde_json::json!(["workflow"]));
    assert_eq!(summary["backends"], serde_json::json!(["codex-agent"]));
    assert_eq!(summary["valid"], true);
    assert_eq!(summary["issues"].as_array().unwrap().len(), 1);
    assert!(
        summary["issues"][0]["path"]
            .as_str()
            .unwrap()
            .contains("notifications")
    );
}

struct FailingPreflight;
impl ProcessRunner for FailingPreflight {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        let revision = spec.args.iter().any(|arg| arg == "rev-parse");
        let stdout = if revision {
            format!("{REVISION}\n").into_bytes()
        } else {
            Vec::new()
        };
        Box::pin(async move {
            Ok(RunResult {
                stdout_retained_bytes: stdout.len() as u64,
                stdout,
                stderr: b"injected failure".to_vec(),
                exit_code: if revision { 0 } else { 1 },
                signaled: false,
                stdout_invalid_utf8: false,
                truncated: false,
                survivors: 0,
            })
        })
    }
}

#[tokio::test]
async fn failed_git_preflight_does_not_mutate_local_registry() {
    let temp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(temp.path()).unwrap();
    let digest = plugin(&root.join("source"));
    std::fs::create_dir(root.join("work")).unwrap();
    std::fs::create_dir_all(root.join("registry/.git")).unwrap();
    std::fs::write(root.join("registry/registry-index.json"), b"previous").unwrap();
    let executable = root.join("fake-git");
    std::fs::write(&executable, b"fake").unwrap();
    let environment = GitEnvironment {
        noko_git_executable: Some(executable.into_os_string()),
        ..Default::default()
    };
    let mut input = request(&root, digest);
    input.dry_run = false;
    input.yes = true;
    let clock = FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap());
    assert!(
        publish(
            &input,
            &clock,
            &FailingPreflight,
            &environment,
            &NoTransport,
            &CancellationToken::new()
        )
        .await
        .is_err()
    );
    assert_eq!(
        std::fs::read(root.join("registry/registry-index.json")).unwrap(),
        b"previous"
    );
    assert!(!root.join("registry/packages").exists());
    assert!(!root.join("work/.noko").exists());
}

#[tokio::test]
async fn projection_failure_after_push_reports_confirmed_state() {
    let temp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(temp.path()).unwrap();
    let digest = plugin(&root.join("source"));
    std::fs::create_dir(root.join("work")).unwrap();
    std::fs::create_dir_all(root.join("registry/.git")).unwrap();
    let executable = root.join("fake-git");
    std::fs::write(&executable, b"fake").unwrap();
    let environment = GitEnvironment {
        noko_git_executable: Some(executable.into_os_string()),
        ..Default::default()
    };
    let mut input = request(&root, digest);
    input.dry_run = false;
    input.yes = true;
    let error = publish(
        &input,
        &FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap()),
        &FailingGit("late"),
        &environment,
        &NoTransport,
        &CancellationToken::new(),
    )
    .await
    .unwrap_err();
    assert!(
        matches!(error, PublishError::PostPushFailure { branch, commit_sha, pr_url: None, .. } if branch == "main" && commit_sha == REVISION)
    );
    assert!(root.join("registry/registry/fixture.json").is_file());
    assert!(
        root.join("work/.noko/package-registry/fixture.json")
            .is_dir()
    );
}
