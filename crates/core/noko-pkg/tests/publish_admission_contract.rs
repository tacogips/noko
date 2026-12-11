#![cfg(unix)]

use noko_clock::FakeClock;
use noko_pkg::{
    github::GitEnvironment,
    integrity::inspect_package,
    manifest::{INTEGRITY_FORMAT, ManifestSource, WorkflowManifest},
    publish::{
        PublishError, PublishMode, PublishRequest, PullRequestRequest, PullRequestTransport,
        publish,
    },
};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use std::{
    collections::BTreeMap,
    fmt::Write as _,
    fs,
    future::Future,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    pin::Pin,
    sync::Mutex,
};
use tokio_util::sync::CancellationToken;

const WORKFLOW: &[u8] = b"{\"workflowId\":\"fixture\",\"nodes\":[]}\n";
const PAYLOAD: &[u8] = b"example payload\n";
const REVISION: &str = "0123456789abcdef0123456789abcdef01234567";
const CONFIGURED: &str = "https://github.com/example/registry";
const REMOTE: &[u8] = b"https://github.com/Example/Registry.git/\n";
const SECRET_MARKER: &str = "fixture-credential";

struct NoTransport;

impl ProcessRunner for NoTransport {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        panic!("publication must not invoke Git for this fixture")
    }
}

impl PullRequestTransport for NoTransport {
    fn create<'a>(
        &'a self,
        _: &'a PullRequestRequest,
    ) -> Pin<Box<dyn Future<Output = Result<String, PublishError>> + Send + 'a>> {
        panic!("publication must not request a pull request")
    }
}

struct Fixture {
    _temp: tempfile::TempDir,
    root: PathBuf,
    request: PublishRequest,
}

impl Fixture {
    fn manifestless() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let source = root.join("source");
        let registry_root = root.join("registry");
        let working_directory = root.join("work");
        for path in [&source, &registry_root, &working_directory] {
            fs::create_dir(path).unwrap();
        }
        fs::write(source.join("workflow.json"), WORKFLOW).unwrap();
        fs::write(source.join("notes.txt"), PAYLOAD).unwrap();
        // Inert VCS fixture. The authored source retains it, while distribution must omit it.
        fs::create_dir(source.join(".git")).unwrap();
        fs::write(source.join(".git/config"), b"private fixture metadata\n").unwrap();
        fs::write(source.join(".hg"), b"fixture marker").unwrap();
        fs::create_dir(source.join(".svn")).unwrap();
        fs::write(source.join(".svn/entries"), b"fixture entries").unwrap();
        let request = PublishRequest {
            source,
            working_directory,
            registry_root,
            registry_id: "main".into(),
            registry_url: Some(CONFIGURED.into()),
            dry_run: true,
            yes: false,
            force: false,
            mode: PublishMode::Direct,
            branch: "main".into(),
            trusted_digest: Some(expected_digest()),
            source_revision: None,
        };
        Self {
            _temp: temp,
            root,
            request,
        }
    }

    fn enable_live(&mut self) {
        self.request.dry_run = false;
        self.request.yes = true;
    }
}

fn clock() -> FakeClock {
    FakeClock::new("2020-01-02T03:04:05Z".parse().unwrap())
}

fn expected_digest() -> String {
    // Independent v1 framing with literal canonical metadata and exact fixture bytes.
    let metadata = br#"{"packageShape":"workflow","workflowManifest":{"kind":"workflow","name":"fixture","tags":["workflow"],"version":"0.1.0","workflowDirectory":"."}}"#;
    let mut frame = b"noko-pkg-sha256-v1\0meta\0".to_vec();
    frame.extend((metadata.len() as u64).to_be_bytes());
    frame.extend(metadata);
    frame.extend(b"files\0");
    frame.extend(2_u64.to_be_bytes());
    for (path, payload) in [
        (b"notes.txt".as_slice(), PAYLOAD),
        (b"workflow.json", WORKFLOW),
    ] {
        frame.extend(b"file\0");
        frame.extend((path.len() as u64).to_be_bytes());
        frame.extend(path);
        frame.push(0);
        frame.extend((payload.len() as u64).to_be_bytes());
        frame.extend(payload);
    }
    let mut digest = String::from("sha256:");
    for byte in ring::digest::digest(&ring::digest::SHA256, &frame).as_ref() {
        write!(digest, "{byte:02x}").unwrap();
    }
    digest
}

fn snapshot(root: &Path) -> BTreeMap<PathBuf, (u32, Option<Vec<u8>>)> {
    fn walk(base: &Path, current: &Path, result: &mut BTreeMap<PathBuf, (u32, Option<Vec<u8>>)>) {
        for entry in fs::read_dir(current).unwrap() {
            let entry = entry.unwrap();
            let path = entry.path();
            let metadata = entry.metadata().unwrap();
            let payload = metadata.is_file().then(|| fs::read(&path).unwrap());
            result.insert(
                path.strip_prefix(base).unwrap().into(),
                (metadata.permissions().mode(), payload),
            );
            if metadata.is_dir() {
                walk(base, &path, result);
            }
        }
    }
    let mut result = BTreeMap::new();
    walk(root, root, &mut result);
    result
}

#[tokio::test]
async fn manifestless_dry_run_returns_the_independent_digest_without_writes() {
    let fixture = Fixture::manifestless();
    let before = snapshot(&fixture.root);
    let response = publish(
        &fixture.request,
        &clock(),
        &NoTransport,
        &GitEnvironment::default(),
        &NoTransport,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert!(response.dry_run && response.valid);
    assert_eq!(response.publication.package_name, "fixture");
    assert_eq!(response.publication.checksum, expected_digest());
    assert!(response.commit_sha.is_none() && response.pr_url.is_none());
    assert_eq!(snapshot(&fixture.root), before);
}

#[tokio::test]
async fn manifestless_live_writes_verified_current_manifest_only_to_distribution_copy() {
    let mut fixture = Fixture::manifestless();
    fixture.enable_live();
    let source_before = snapshot(&fixture.request.source);
    let response = publish(
        &fixture.request,
        &clock(),
        &NoTransport,
        &GitEnvironment::default(),
        &NoTransport,
        &CancellationToken::new(),
    )
    .await
    .unwrap();
    assert!(!response.dry_run && response.valid);
    assert_eq!(response.publication.checksum, expected_digest());
    assert!(response.commit_sha.is_none() && response.pr_url.is_none());
    assert_eq!(snapshot(&fixture.request.source), source_before);
    let copied = fixture
        .request
        .registry_root
        .join("packages/fixture/workflow");
    let raw_manifest = fs::read(copied.join("noko-package.json")).unwrap();
    let manifest = WorkflowManifest::decode(&raw_manifest, ManifestSource::Noko).unwrap();
    assert_eq!(manifest.name, "fixture");
    assert_eq!(manifest.version.as_deref(), Some("0.1.0"));
    assert_eq!(manifest.workflow_directory.as_deref(), Some("."));
    let integrity = manifest.integrity.unwrap();
    assert_eq!(integrity.algorithm, "sha256");
    assert_eq!(integrity.format.as_deref(), Some(INTEGRITY_FORMAT));
    assert_eq!(integrity.digest, expected_digest());
    assert_eq!(fs::read(copied.join("workflow.json")).unwrap(), WORKFLOW);
    assert_eq!(fs::read(copied.join("notes.txt")).unwrap(), PAYLOAD);
    let installed = inspect_package(&copied).unwrap();
    assert_eq!(installed.digest(), expected_digest());
    assert_eq!(installed.declared_checksum_matches(), Some(true));
    assert!(!fixture.request.registry_root.join(".git").exists());
    let files = snapshot(&copied);
    let got: Vec<_> = files.keys().map(|path| path.to_str().unwrap()).collect();
    assert_eq!(got, ["noko-package.json", "notes.txt", "workflow.json"]);
}

struct OriginGit {
    fetch: &'static [u8],
    push: &'static [u8],
    calls: Mutex<Vec<Vec<String>>>,
}

impl ProcessRunner for OriginGit {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        let stdout = match &spec.args[2..] {
            [command, head] if command == "rev-parse" && head == "HEAD" => {
                format!("{REVISION}\n").into_bytes()
            }
            [remote, get_url, all, origin]
                if remote == "remote"
                    && get_url == "get-url"
                    && all == "--all"
                    && origin == "origin" =>
            {
                self.fetch.into()
            }
            [remote, get_url, push, all, origin]
                if remote == "remote"
                    && get_url == "get-url"
                    && push == "--push"
                    && all == "--all"
                    && origin == "origin" =>
            {
                self.push.into()
            }
            args => panic!("unauthorized destination reached an unexpected Git command: {args:?}"),
        };
        self.calls.lock().unwrap().push(spec.args);
        Box::pin(async move {
            Ok(RunResult {
                stdout_retained_bytes: stdout.len() as u64,
                stdout,
                ..RunResult::default()
            })
        })
    }
}

#[tokio::test]
async fn remote_mismatch_or_multiple_push_origins_is_sanitized_and_denied_before_mutation() {
    for (fetch, push, remote_calls) in [
        (b"https://github.com/example/other\n".as_slice(), REMOTE, 1),
        (b"https://user:fixture-credential@github.com/example/registry\n", REMOTE, 1),
        (REMOTE, b"https://github.com/example/other\n", 2),
        (REMOTE, b"https://github.com/example/registry\nhttps://github.com/Example/Registry.git/\n", 2),
        (REMOTE, b"https://github.com/example/registry\nhttps://user:fixture-credential@github.com/example/registry\n", 2),
    ] {
        let mut fixture = Fixture::manifestless();
        fixture.enable_live();
        let checkout = &fixture.request.registry_root;
        fs::create_dir(checkout.join(".git")).unwrap();
        fs::write(checkout.join(".git/index"), b"previous git index").unwrap();
        fs::write(checkout.join("registry-index.json"), b"previous registry index").unwrap();
        fs::write(fixture.request.working_directory.join("sentinel"), b"working bytes").unwrap();
        let executable = fixture.root.join("fake-git");
        fs::write(&executable, b"fixture process runner only").unwrap();
        let env = GitEnvironment { noko_git_executable: Some(executable.into_os_string()), ..Default::default() };
        let git = OriginGit { fetch, push, calls: Mutex::new(Vec::new()) };
        let before = snapshot(&fixture.root);
        let error = publish(&fixture.request, &clock(), &git, &env, &NoTransport, &CancellationToken::new()).await.unwrap_err();
        assert!(matches!(error, PublishError::DestinationMismatch));
        let shown = format!("{error:?}: {error}");
        assert!(!shown.contains(SECRET_MARKER));
        assert!(!shown.contains("https://"));
        assert_eq!(snapshot(&fixture.root), before);

        let calls = git.calls.into_inner().unwrap();
        assert_eq!(calls.len(), 1 + remote_calls);
        assert_eq!(&calls[0][..2], &["-C", fixture.request.source.to_str().unwrap()]);
        for args in &calls[1..] {
            assert_eq!(&args[..2], &["-C", checkout.to_str().unwrap()]);
        }
        assert_eq!(&calls[1][2..], &["remote", "get-url", "--all", "origin"]);
        if remote_calls == 2 {
            assert_eq!(&calls[2][2..], &["remote", "get-url", "--push", "--all", "origin"]);
        }
    }
}

#[derive(Clone, Copy)]
enum PublicationChange {
    AddedToLive,
    ChangedBackup,
    ReplacedProjection,
    ReplacedStaging,
}

struct ChangeDuringGit {
    change: PublicationChange,
    checkout: PathBuf,
    working: PathBuf,
    affected: Mutex<Option<(PathBuf, u64)>>,
}

impl ChangeDuringGit {
    const FILES: [&str; 5] = [
        "packages/fixture/workflow/noko-package.json",
        "packages/fixture/workflow/notes.txt",
        "packages/fixture/workflow/workflow.json",
        "registry-index.json",
        "registry/fixture.json",
    ];

    fn index_entries(&self) -> Vec<u8> {
        let mut output = String::new();
        for path in Self::FILES {
            let bytes = fs::read(self.checkout.join(path)).unwrap();
            let mut frame = format!("blob {}\0", bytes.len()).into_bytes();
            frame.extend(bytes);
            let digest = ring::digest::digest(&ring::digest::SHA1_FOR_LEGACY_USE_ONLY, &frame);
            output.push_str("100644 ");
            for byte in digest.as_ref() {
                write!(output, "{byte:02x}").unwrap();
            }
            write!(output, " 0\t{path}\0").unwrap();
        }
        output.into_bytes()
    }
}

impl ProcessRunner for ChangeDuringGit {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        use std::os::unix::fs::MetadataExt as _;
        let verb = spec.args[2].as_str();
        let actual_push = verb == "push" && !spec.args.iter().any(|arg| arg == "--dry-run");
        let fail = matches!(self.change, PublicationChange::AddedToLive) && verb == "add";
        if fail || actual_push {
            let path = match self.change {
                PublicationChange::AddedToLive => {
                    self.checkout.join("packages/fixture/independent.txt")
                }
                PublicationChange::ChangedBackup => {
                    let packages = self.checkout.join("packages");
                    let backup = fs::read_dir(&packages)
                        .unwrap()
                        .map(|entry| entry.unwrap().path())
                        .find(|path| {
                            path.file_name()
                                .unwrap()
                                .to_str()
                                .unwrap()
                                .starts_with(".noko-publish-backup-")
                        })
                        .unwrap();
                    backup.join("independent.txt")
                }
                PublicationChange::ReplacedProjection => {
                    let path = self.working.join(".noko/package-registry/fixture.json");
                    fs::rename(&path, path.with_extension("saved")).unwrap();
                    path
                }
                PublicationChange::ReplacedStaging => {
                    fs::rename(self.working.join(".noko"), self.working.join("old-noko")).unwrap();
                    let target = self.working.join(".noko/package-registry/fixture.json");
                    fs::create_dir_all(target.parent().unwrap()).unwrap();
                    target
                }
            };
            fs::write(&path, b"independent publication fixture bytes").unwrap();
            let mut affected = self.affected.lock().unwrap();
            assert!(affected.is_none(), "mutation must be triggered once");
            let inode = fs::metadata(&path).unwrap().ino();
            *affected = Some((path, inode));
        }
        let stdout = match verb {
            "rev-parse" | "commit-tree" | "write-tree" => format!("{REVISION}\n").into_bytes(),
            "remote" => REMOTE.into(),
            "diff" => b"registry/fixture.json\0".to_vec(),
            "ls-files" => self.index_entries(),
            _ => Vec::new(),
        };
        Box::pin(async move {
            Ok(RunResult {
                stdout_retained_bytes: stdout.len() as u64,
                stdout,
                exit_code: i32::from(fail),
                ..RunResult::default()
            })
        })
    }
}

fn inode_and_bytes(path: &Path) -> (u64, Vec<u8>) {
    use std::os::unix::fs::MetadataExt as _;
    (fs::metadata(path).unwrap().ino(), fs::read(path).unwrap())
}

#[tokio::test]
async fn publication_never_recursively_deletes_independently_changed_trees() {
    for change in [
        PublicationChange::AddedToLive,
        PublicationChange::ChangedBackup,
    ] {
        let mut fixture = Fixture::manifestless();
        fixture.enable_live();
        if matches!(change, PublicationChange::ChangedBackup) {
            publish(
                &fixture.request,
                &clock(),
                &NoTransport,
                &GitEnvironment::default(),
                &NoTransport,
                &CancellationToken::new(),
            )
            .await
            .unwrap();
            fixture.request.force = true;
        }
        fs::create_dir(fixture.request.registry_root.join(".git")).unwrap();
        let executable = fixture.root.join("fake-git");
        fs::write(&executable, b"fixture process runner only").unwrap();
        let runner = ChangeDuringGit {
            change,
            checkout: fixture.request.registry_root.clone(),
            working: fixture.request.working_directory.clone(),
            affected: Mutex::new(None),
        };
        let env = GitEnvironment {
            noko_git_executable: Some(executable.into_os_string()),
            ..Default::default()
        };
        let result = publish(
            &fixture.request,
            &clock(),
            &runner,
            &env,
            &NoTransport,
            &CancellationToken::new(),
        )
        .await;
        let (path, inode) = runner.affected.into_inner().unwrap().unwrap();
        assert_eq!(
            inode_and_bytes(&path),
            (inode, b"independent publication fixture bytes".to_vec())
        );
        if matches!(change, PublicationChange::ChangedBackup) {
            assert!(matches!(
                result,
                Err(PublishError::PostPushFailure { branch, commit_sha, pr_url: None, .. })
                    if branch == "main" && commit_sha == REVISION
            ));
        } else {
            assert!(matches!(result, Err(PublishError::AddUncertain(_))));
        }
        assert!(
            fixture
                .request
                .registry_root
                .join("packages/fixture/workflow/workflow.json")
                .is_file()
        );
    }
}

#[tokio::test]
async fn post_push_projection_preserves_leaf_and_staging_substitutions() {
    for change in [
        PublicationChange::ReplacedProjection,
        PublicationChange::ReplacedStaging,
    ] {
        let mut fixture = Fixture::manifestless();
        fixture.enable_live();
        fs::create_dir(fixture.request.registry_root.join(".git")).unwrap();
        let executable = fixture.root.join("fake-git");
        fs::write(&executable, b"fixture process runner only").unwrap();
        let runner = ChangeDuringGit {
            change,
            checkout: fixture.request.registry_root.clone(),
            working: fixture.request.working_directory.clone(),
            affected: Mutex::new(None),
        };
        let env = GitEnvironment {
            noko_git_executable: Some(executable.into_os_string()),
            ..Default::default()
        };
        let result = publish(
            &fixture.request,
            &clock(),
            &runner,
            &env,
            &NoTransport,
            &CancellationToken::new(),
        )
        .await;
        let (path, inode) = runner.affected.into_inner().unwrap().unwrap();
        assert_eq!(
            inode_and_bytes(&path),
            (inode, b"independent publication fixture bytes".to_vec())
        );
        assert!(matches!(
            result,
            Err(PublishError::PostPushFailure { branch, commit_sha, pr_url: None, .. })
                if branch == "main" && commit_sha == REVISION
        ));
    }
}

#[tokio::test]
async fn no_force_admission_preserves_a_trusted_record_with_no_package() {
    let mut fixture = Fixture::manifestless();
    fixture.enable_live();
    let records = fixture.request.registry_root.join("registry");
    fs::create_dir(&records).unwrap();
    let record = records.join("fixture.json");
    fs::write(&record, b"prior trusted record").unwrap();
    let prior = inode_and_bytes(&record);
    let index = fixture.request.registry_root.join("registry-index.json");
    fs::write(&index, b"prior registry index").unwrap();
    let prior_index = inode_and_bytes(&index);
    let result = publish(
        &fixture.request,
        &clock(),
        &NoTransport,
        &GitEnvironment::default(),
        &NoTransport,
        &CancellationToken::new(),
    )
    .await;
    assert!(matches!(
        result,
        Err(PublishError::Filesystem(
            noko_fsafe::FsafeError::AlreadyExists
        ))
    ));
    assert_eq!(inode_and_bytes(&record), prior);
    assert_eq!(inode_and_bytes(&index), prior_index);
    assert!(
        !fixture
            .request
            .registry_root
            .join("packages/fixture")
            .exists()
    );
}
