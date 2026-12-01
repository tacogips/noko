use noko_gitexec::{FinalizationStore, TrustedGitExecutable};
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::PathBuf,
};

fn fixture() -> tempfile::TempDir {
    let root =
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../target/test-tmp/git-finalization");
    fs::create_dir_all(&root).unwrap();
    tempfile::Builder::new()
        .prefix("foundation-")
        .tempdir_in(root.canonicalize().unwrap())
        .unwrap()
}

fn synthetic_repository(fixture: &tempfile::TempDir) -> noko_gitexec::RepositoryIdentity {
    let root = fixture.path().join("repo-for-command");
    let git = root.join(".git");
    fs::create_dir_all(git.join("objects")).unwrap();
    fs::write(git.join("index"), b"index").unwrap();
    fs::write(
        git.join("config"),
        b"[user]\nname = Local Override\nemail = local@example.invalid\n",
    )
    .unwrap();
    let paths = noko_gitexec::RepositoryPaths {
        top_level: root.clone(),
        git_dir: git.clone(),
        common_dir: git.clone(),
        objects: git.join("objects"),
        index: git.join("index"),
        object_format: "sha1".into(),
    };
    discover(fixture, &paths).unwrap()
}

fn mock(
    paths: &noko_gitexec::RepositoryPaths,
) -> impl FnMut(noko_procrun::CommandSpec) -> Result<noko_procrun::RunResult, noko_fsafe::FsafeError> + '_
{
    move |spec| {
        assert!(!spec.inherit_env);
        assert_eq!(spec.stdout_limit, Some(4096));
        let arg = spec.args.last().unwrap().as_str();
        let value = match arg {
            "--show-toplevel" => paths.top_level.to_str().unwrap(),
            "--absolute-git-dir" => paths.git_dir.to_str().unwrap(),
            "--git-common-dir" => paths.common_dir.to_str().unwrap(),
            "objects" => paths.objects.to_str().unwrap(),
            "index" => paths.index.to_str().unwrap(),
            "--show-object-format" => &paths.object_format,
            _ => panic!("unexpected discovery"),
        };
        Ok(noko_procrun::RunResult {
            stdout: format!("{value}\n").into_bytes(),
            ..Default::default()
        })
    }
}

fn discover(
    fixture: &tempfile::TempDir,
    paths: &noko_gitexec::RepositoryPaths,
) -> Result<noko_gitexec::RepositoryIdentity, noko_fsafe::FsafeError> {
    use noko_clock::Clock;
    let executable = fixture.path().join("discovery-git");
    if !executable.exists() {
        fs::write(&executable, b"fixture").unwrap();
        fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let git = TrustedGitExecutable::admit(&executable)?;
    let store = FinalizationStore::open(
        &fixture.path().join("discovery-state"),
        &paths.top_level,
        &[],
    )
    .unwrap();
    let hooks = store.empty_hooks().unwrap();
    noko_gitexec::RepositoryIdentity::discover(
        &paths.top_level,
        &git,
        &hooks,
        noko_clock::SystemClock.now(),
        &mut mock(paths),
    )
}

#[test]
fn host_identity_is_exact_and_never_resolves_git_identity() {
    use noko_clock::Clock;
    use noko_gitexec::{
        CommitBinding, CommitGrantCandidate, CommitInput, GitInvocation, PreparePolicy,
        prepare_commit_with_identity,
    };
    for scenario in ["ok", "empty"] {
        let fixture = fixture();
        let repository = synthetic_repository(&fixture);
        if scenario == "symlink" {
            symlink("missing", repository.paths.top_level.join("file")).unwrap();
        } else if !matches!(scenario, "tracked_deletion" | "untracked_deletion") {
            fs::write(
                repository.paths.top_level.join("file"),
                b"approved contents",
            )
            .unwrap();
        }
        let executable =
            TrustedGitExecutable::admit(&fixture.path().join("discovery-git")).unwrap();
        let state_root =
            noko_gitexec::GitStateRoot::open(&fixture.path().join("prepare-state"), &[]).unwrap();
        let store = state_root.store(&repository, &[]).unwrap();
        let hooks = store.empty_hooks().unwrap();
        let invocation = GitInvocation {
            git: &executable,
            repository: &repository,
            empty_hooks: &hooks,
            store: &store,
            deadline: noko_clock::SystemClock.now(),
        };
        let input = CommitInput {
            files: vec![
                if scenario == "traversal" {
                    "../file"
                } else {
                    "file"
                }
                .into(),
            ],
            message: "approved message".into(),
        };
        let binding = CommitBinding {
            repository: "repo".into(),
            workflow_id: "workflow".into(),
            step_id: "step".into(),
            route: "commit".into(),
            chain_id: "b".repeat(64),
            workflow_execution_id: "workflow".into(),
            step_execution_id: "step".into(),
            attempt: 1,
            capability_digest: "a".repeat(64),
        };
        let mut discovery = mock(&repository.paths);
        let mut commands = Vec::new();
        let mut diff_count = 0;
        let mut run = |spec: noko_procrun::CommandSpec| {
            if spec.stdout_limit == Some(4096) {
                return discovery(spec);
            }
            assert!(!spec.inherit_env);
            assert_eq!(spec.output_limit, Some(1024 * 1024));
            assert!(
                spec.env
                    .iter()
                    .any(|(k, v)| k == "GIT_LITERAL_PATHSPECS" && v == "1")
            );
            let index = spec
                .env
                .iter()
                .find(|(k, _)| k == "GIT_INDEX_FILE")
                .unwrap()
                .1
                .clone();
            assert!(index.starts_with(store.path().to_str().unwrap()));
            let args = spec.args.clone();
            let value = if args.iter().any(|x| x == "HEAD^{commit}") {
                format!("{}\n", "a".repeat(40)).into_bytes()
            } else if args.iter().any(|x| x == "HEAD^{tree}") {
                format!("{}\n", "b".repeat(40)).into_bytes()
            } else if args.iter().any(|x| x == "symbolic-ref") {
                b"refs/heads/task\n".to_vec()
            } else if args.iter().any(|x| x == "diff") {
                diff_count += 1;
                if scenario == "outside" {
                    b"other\0".to_vec()
                } else if diff_count == 1 {
                    vec![]
                } else {
                    b"file\0".to_vec()
                }
            } else if args.iter().any(|x| x == "ls-files") {
                if scenario == "tracked_deletion" {
                    format!("100644 {} 0\tfile\0", "c".repeat(40)).into_bytes()
                } else {
                    vec![]
                }
            } else if args.iter().any(|x| x == "check-attr") {
                assert_eq!(spec.stdin.as_deref(), Some(&b"file\0"[..]));
                if scenario == "filter" {
                    b"file\0filter\0danger\0".to_vec()
                } else {
                    b"file\0filter\0unspecified\0".to_vec()
                }
            } else if args.iter().any(|x| x == "config") {
                b"true\n".to_vec()
            } else if args.iter().any(|x| x == "hash-object") {
                assert_eq!(spec.stdin.as_deref(), Some(&b"approved contents"[..]));
                format!("{}\n", "c".repeat(40)).into_bytes()
            } else if args.iter().any(|x| x == "update-index") {
                if scenario == "tracked_deletion" {
                    assert!(args.iter().any(|x| x == "--force-remove"));
                }
                fs::write(index, b"prepared index").unwrap();
                vec![]
            } else if args.iter().any(|x| x == "write-tree") {
                format!("{}\n", "d".repeat(40)).into_bytes()
            } else if args.iter().any(|x| x == "var") {
                panic!("host path consulted configured identity");
            } else if args.iter().any(|x| x == "commit-tree") {
                assert_eq!(spec.stdin.as_deref(), Some(&b"approved message\n"[..]));
                for (key, expected) in [
                    ("GIT_AUTHOR_NAME", "Host Name"),
                    ("GIT_COMMITTER_NAME", "Host Name"),
                    (
                        "GIT_AUTHOR_EMAIL",
                        if scenario == "empty" {
                            ""
                        } else {
                            "123+name@users.noreply.github.com"
                        },
                    ),
                    (
                        "GIT_COMMITTER_EMAIL",
                        if scenario == "empty" {
                            ""
                        } else {
                            "123+name@users.noreply.github.com"
                        },
                    ),
                    ("GIT_AUTHOR_DATE", "@1700000000 +0000"),
                    ("GIT_COMMITTER_DATE", "@1700000000 +0000"),
                ] {
                    assert_eq!(
                        spec.env
                            .iter()
                            .filter(|(k, _)| k == key)
                            .map(|(_, v)| v.as_str())
                            .collect::<Vec<_>>(),
                        vec![expected]
                    );
                }
                format!("{}\n", "e".repeat(40)).into_bytes()
            } else {
                panic!("unexpected command {args:?}")
            };
            commands.push(args);
            Ok(noko_procrun::RunResult {
                stdout: value,
                ..Default::default()
            })
        };
        let grant = CommitGrantCandidate::new(
            "owner".into(),
            "origin".into(),
            "workflow".into(),
            repository.paths.top_level.clone(),
            repository.paths.common_dir.clone(),
            (scenario != "empty").then(|| "123+name@users.noreply.github.com".into()),
            1,
            100,
            std::time::Duration::from_secs(5),
            |_, _| true,
        )
        .unwrap();
        let identity = grant.identity("Host Name", 1700000000).unwrap();
        let result = prepare_commit_with_identity(
            &invocation,
            &store,
            &binding,
            &input,
            &"f".repeat(32),
            &PreparePolicy {
                verified_owner_noreply: Some("123+name@users.noreply.github.com"),
                environment: &[],
            },
            &identity,
            &mut run,
        );
        if matches!(scenario, "ok" | "empty") {
            let (journal, index) = result.unwrap();
            assert_eq!(index, b"prepared index");
            assert_eq!(journal.candidate, "e".repeat(40));
            if scenario == "ok" {
                assert!(
                    commands
                        .iter()
                        .any(|args| args.iter().any(|arg| arg == "--no-filters"))
                );
            }
            assert_eq!(fs::read(&repository.paths.index).unwrap(), b"index");
        } else {
            assert!(result.is_err());
            assert!(
                !commands
                    .iter()
                    .any(|args| args.iter().any(|arg| arg == "commit-tree"))
            );
        }
        use noko_gitexec::{CommitBackend, GitCommitBackend, HostGitCommitBackend};
        let base = "a".repeat(64);
        let expected = identity.bind_capability_digest(&base).unwrap();
        let other_identity = grant.identity("Other", 1700000000).unwrap();
        let mut check = binding.clone();
        check.capability_digest = expected;
        let mut unused_runner = |_| unreachable!("binding validation must not run Git");
        let backend = HostGitCommitBackend {
            backend: GitCommitBackend {
                invocation,
                store: &store,
                policy: PreparePolicy {
                    verified_owner_noreply: None,
                    environment: &[],
                },
                run: &mut unused_runner,
            },
            identity: &identity,
            base_capability_digest: &base,
        };
        assert!(backend.check_binding(&check).is_ok());
        check.capability_digest = other_identity.bind_capability_digest(&base).unwrap();
        assert!(backend.check_binding(&check).is_err());
        assert!(
            fs::read_dir(store.path().join("tmp"))
                .unwrap()
                .next()
                .is_none()
        );
    }
}
