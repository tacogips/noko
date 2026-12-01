use noko_gitexec::{FinalizationStore, StoreError, TrustedGitExecutable};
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

#[test]
fn store_create_is_idempotent_bounded_and_rejects_collisions_and_links() {
    let fixture = fixture();
    let store = FinalizationStore::open(
        &fixture.path().join("state"),
        &fixture.path().join("repository"),
        &[],
    )
    .unwrap();
    let _lock = store.lock().unwrap();
    store.create("journals/key", b"record").unwrap();
    store.create("journals/key", b"record").unwrap();
    assert!(matches!(
        store.create("journals/key", b"different"),
        Err(StoreError::Collision)
    ));
    assert_eq!(store.read("journals/key", 6).unwrap(), b"record");
    assert!(store.read("journals/key", 5).is_err());
    symlink("key", store.path().join("journals/link")).unwrap();
    assert!(store.read("journals/link", 100).is_err());
    assert!(store.create("../escape", b"bad").is_err());
}

#[test]
fn executable_rejects_links_and_writable_files() {
    let fixture = fixture();
    let path = fixture.path().join("git");
    fs::write(&path, b"#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o777)).unwrap();
    assert!(TrustedGitExecutable::admit(&path).is_err());
    symlink(&path, fixture.path().join("link")).unwrap();
    assert!(TrustedGitExecutable::admit(&fixture.path().join("link")).is_err());
    assert!(TrustedGitExecutable::admit(std::path::Path::new("git")).is_err());
}

#[test]
fn store_refuses_overlap_before_creating_directories() {
    let fixture = fixture();
    let repo = fixture.path().join("repository");
    fs::create_dir(&repo).unwrap();
    assert!(FinalizationStore::open(&repo.join("state"), &repo, &[]).is_err());
    assert!(!repo.join("state").exists());
    assert!(
        FinalizationStore::open(
            &fixture.path().join("state"),
            &repo,
            &[fixture.path().join("state/reserved")]
        )
        .is_err()
    );
}

#[test]
fn command_excludes_unapproved_environment_and_pins_repository() {
    use noko_clock::Clock;
    use noko_gitexec::{GitInvocation, GitPlumbing};
    let fixture = fixture();
    let executable = fixture.path().join("git");
    fs::write(&executable, b"#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    let executable = TrustedGitExecutable::admit(&executable).unwrap();
    let repository = synthetic_repository(&fixture);
    let state_root = noko_gitexec::GitStateRoot::open(&fixture.path().join("state"), &[]).unwrap();
    let store = state_root.store(&repository, &[]).unwrap();
    let hooks = store.empty_hooks().unwrap();
    let mut run = mock(&repository.paths);
    let invocation = GitInvocation {
        git: &executable,
        repository: &repository,
        empty_hooks: &hooks,
        store: &store,
        deadline: noko_clock::SystemClock.now(),
    };
    let env = vec![
        ("HOME".into(), "home".into()),
        ("GIT_DIR".into(), "hostile".into()),
        ("SSH_AUTH_SOCK".into(), "socket".into()),
    ];
    let command = invocation
        .command(
            &GitPlumbing::try_from(["write-tree".to_owned()].as_slice()).unwrap(),
            &env,
            &mut run,
        )
        .unwrap();
    assert!(!command.inherit_env);
    let expected_env: Vec<(String, String)> = vec![
        ("GIT_TERMINAL_PROMPT".into(), "0".into()),
        ("GIT_PAGER".into(), "cat".into()),
        ("GIT_LITERAL_PATHSPECS".into(), "1".into()),
        ("GIT_OPTIONAL_LOCKS".into(), "0".into()),
        (
            "GIT_GRAFT_FILE".into(),
            store.path().join("empty-grafts").to_str().unwrap().into(),
        ),
        ("GIT_CONFIG_NOSYSTEM".into(), "1".into()),
        ("GIT_CONFIG_GLOBAL".into(), "/dev/null".into()),
        ("GIT_ATTR_NOSYSTEM".into(), "1".into()),
        ("GIT_NO_REPLACE_OBJECTS".into(), "1".into()),
        (
            "GIT_CEILING_DIRECTORIES".into(),
            repository
                .paths
                .top_level
                .parent()
                .unwrap()
                .to_str()
                .unwrap()
                .into(),
        ),
    ];
    assert_eq!(command.env, expected_env);
    let mut expected_args: Vec<String> = vec![
        "--no-replace-objects".into(),
        "--git-dir".into(),
        repository.paths.git_dir.to_str().unwrap().into(),
        "--work-tree".into(),
        repository.paths.top_level.to_str().unwrap().into(),
    ];
    for setting in [
        format!(
            "core.hooksPath={}",
            store.path().join("empty-hooks").display()
        ),
        "core.fsmonitor=false".into(),
        "commit.gpgSign=false".into(),
        "tag.gpgSign=false".into(),
        "credential.interactive=never".into(),
        "http.proxy=".into(),
        "http.extraHeader=".into(),
        "http.cookieFile=".into(),
        "core.pager=cat".into(),
        "gc.auto=0".into(),
        "maintenance.auto=false".into(),
        "core.splitIndex=false".into(),
        "core.untrackedCache=false".into(),
        "index.sparse=false".into(),
        "core.sparseCheckout=false".into(),
        "core.attributesFile=/dev/null".into(),
        "core.sharedRepository=umask".into(),
        "protocol.allow=never".into(),
        "core.askPass=".into(),
        "core.editor=false".into(),
    ] {
        expected_args.extend(["-c".into(), setting]);
    }
    expected_args.push("write-tree".into());
    assert_eq!(command.args, expected_args);
    assert!(
        !command
            .env
            .iter()
            .any(|(key, _)| key == "GIT_DIR" || key == "SSH_AUTH_SOCK" || key == "HOME")
    );
    assert!(
        command
            .env
            .contains(&("GIT_CONFIG_NOSYSTEM".into(), "1".into()))
    );
    assert!(
        command
            .env
            .contains(&("GIT_CONFIG_GLOBAL".into(), "/dev/null".into()))
    );
    for setting in [
        "gc.auto=0",
        "maintenance.auto=false",
        "core.splitIndex=false",
        "core.untrackedCache=false",
        "index.sparse=false",
        "core.sparseCheckout=false",
        "core.attributesFile=/dev/null",
        "core.sharedRepository=umask",
        "protocol.allow=never",
        "core.askPass=",
        "core.editor=false",
    ] {
        assert!(command.args.windows(2).any(|pair| pair == ["-c", setting]));
    }
    assert_eq!(command.args.last().unwrap(), "write-tree");
    assert!(
        command
            .env
            .contains(&("GIT_ATTR_NOSYSTEM".into(), "1".into()))
    );
    assert!(
        command
            .env
            .contains(&("GIT_NO_REPLACE_OBJECTS".into(), "1".into()))
    );
    assert!(
        command.env.contains(&(
            "GIT_CEILING_DIRECTORIES".into(),
            repository
                .paths
                .top_level
                .parent()
                .unwrap()
                .to_str()
                .unwrap()
                .into()
        ))
    );
    assert!(command.args.contains(&"--git-dir".into()));
    assert!(command.args.contains(&"--work-tree".into()));
    assert_eq!(command.output_limit, Some(1024 * 1024));
    let probe_args: Vec<String> = [
        "config",
        "--type=bool",
        "--default=false",
        "--get",
        "core.sparseCheckout",
    ]
    .into_iter()
    .map(str::to_owned)
    .collect();
    let probe = invocation
        .command(
            &GitPlumbing::try_from(probe_args.as_slice()).unwrap(),
            &env,
            &mut run,
        )
        .unwrap();
    assert!(
        !probe
            .args
            .iter()
            .any(|arg| arg == "core.sparseCheckout=false")
    );
    assert!(probe.args.ends_with(&probe_args));
    let graft = store.path().join("empty-grafts");
    let mut drift = |spec| {
        fs::rename(&graft, store.path().join("old-grafts")).unwrap();
        fs::write(&graft, b"").unwrap();
        fs::set_permissions(&graft, fs::Permissions::from_mode(0o600)).unwrap();
        run(spec)
    };
    assert!(
        invocation
            .command(
                &GitPlumbing::try_from(["write-tree".to_owned()].as_slice()).unwrap(),
                &env,
                &mut drift,
            )
            .is_err()
    );
}

#[test]
fn executable_replacement_is_rejected_before_command_construction() {
    use noko_clock::Clock;
    use noko_gitexec::{GitInvocation, GitPlumbing};
    let fixture = fixture();
    let path = fixture.path().join("git");
    fs::write(&path, b"original").unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
    let admitted = TrustedGitExecutable::admit(&path).unwrap();
    fs::rename(&path, fixture.path().join("old")).unwrap();
    fs::write(&path, b"replacement").unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
    let repository = synthetic_repository(&fixture);
    let state_root = noko_gitexec::GitStateRoot::open(&fixture.path().join("state"), &[]).unwrap();
    let store = state_root.store(&repository, &[]).unwrap();
    let hooks = store.empty_hooks().unwrap();
    let mut run = mock(&repository.paths);
    let invocation = GitInvocation {
        git: &admitted,
        repository: &repository,
        empty_hooks: &hooks,
        store: &store,
        deadline: noko_clock::SystemClock.now(),
    };
    assert!(
        invocation
            .command(
                &GitPlumbing::try_from(["write-tree".to_owned()].as_slice()).unwrap(),
                &[],
                &mut run
            )
            .is_err()
    );
}

#[test]
fn repository_snapshot_rechecks_bound_entries_and_rejects_changes() {
    use noko_gitexec::RepositoryPaths;
    let fixture = fixture();
    let root = fixture.path().join("repository");
    let git = root.join(".git");
    fs::create_dir_all(git.join("objects")).unwrap();
    fs::write(git.join("index"), b"index").unwrap();
    let paths = RepositoryPaths {
        top_level: root.clone(),
        git_dir: git.clone(),
        common_dir: git.clone(),
        objects: git.join("objects"),
        index: git.join("index"),
        object_format: "sha256".into(),
    };
    let identity = discover(&fixture, &paths).unwrap();
    identity.require_current().unwrap();
    fs::rename(git.join("index"), git.join("old-index")).unwrap();
    fs::write(git.join("index"), b"replacement").unwrap();
    identity.require_current().unwrap();
    fs::hard_link(git.join("index"), git.join("alias")).unwrap();
    assert!(identity.require_current().is_err());
    assert!(discover(&fixture, &paths).is_err());
    let mut different = paths.clone();
    different.object_format = "sha1".into();
    assert_ne!(paths, different);
}

#[test]
fn linked_worktree_requires_matching_backpointer_and_common_binding() {
    use noko_gitexec::RepositoryPaths;
    let fixture = fixture();
    let root = fixture.path().join("repository");
    let common = fixture.path().join("common");
    let git = common.join("worktrees/task");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&git).unwrap();
    fs::create_dir(common.join("objects")).unwrap();
    fs::write(root.join(".git"), format!("gitdir: {}\n", git.display())).unwrap();
    fs::write(
        git.join("gitdir"),
        format!("{}\n", root.join(".git").display()),
    )
    .unwrap();
    fs::write(git.join("commondir"), "../..\n").unwrap();
    fs::write(git.join("index"), b"index").unwrap();
    let paths = RepositoryPaths {
        top_level: root.clone(),
        git_dir: git.clone(),
        common_dir: common.clone(),
        objects: common.join("objects"),
        index: git.join("index"),
        object_format: "sha1".into(),
    };
    let identity = discover(&fixture, &paths).unwrap();
    identity.require_current().unwrap();
    fs::write(git.join("gitdir"), "wrong\n").unwrap();
    assert!(identity.require_current().is_err());
}

fn synthetic_repository(fixture: &tempfile::TempDir) -> noko_gitexec::RepositoryIdentity {
    let root = fixture.path().join("repo-for-command");
    let git = root.join(".git");
    fs::create_dir_all(git.join("objects")).unwrap();
    fs::write(git.join("index"), b"index").unwrap();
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
fn discovery_rejects_failed_oversized_and_changing_results() {
    use noko_clock::Clock;
    let fixture = fixture();
    let repository = synthetic_repository(&fixture);
    let executable = fixture.path().join("discovery-git");
    let git = TrustedGitExecutable::admit(&executable).unwrap();
    let state_root =
        noko_gitexec::GitStateRoot::open(&fixture.path().join("discovery-state"), &[]).unwrap();
    let store = state_root.store(&repository, &[]).unwrap();
    let hooks = store.empty_hooks().unwrap();
    let deadline = noko_clock::SystemClock.now();
    let mut failed = |_| {
        Ok(noko_procrun::RunResult {
            exit_code: 1,
            ..Default::default()
        })
    };
    assert!(
        noko_gitexec::RepositoryIdentity::discover(
            &repository.paths.top_level,
            &git,
            &hooks,
            deadline,
            &mut failed
        )
        .is_err()
    );
    let mut oversized = |_| {
        Ok(noko_procrun::RunResult {
            stdout: vec![b'x'; 4097],
            ..Default::default()
        })
    };
    assert!(
        noko_gitexec::RepositoryIdentity::discover(
            &repository.paths.top_level,
            &git,
            &hooks,
            deadline,
            &mut oversized
        )
        .is_err()
    );
    let mut count = 0;
    let mut original = mock(&repository.paths);
    let mut changed = |spec| {
        count += 1;
        if count == 7 {
            Ok(noko_procrun::RunResult {
                stdout: b"/different\n".to_vec(),
                ..Default::default()
            })
        } else {
            original(spec)
        }
    };
    assert!(
        noko_gitexec::RepositoryIdentity::discover(
            &repository.paths.top_level,
            &git,
            &hooks,
            deadline,
            &mut changed
        )
        .is_err()
    );
    fs::write(store.path().join("empty-hooks/pre-commit"), b"bad").unwrap();
    assert!(store.empty_hooks().is_err());
    assert!(
        repository
            .revalidate(&git, &hooks, deadline, &mut mock(&repository.paths))
            .is_err()
    );
}

#[test]
fn prepare_uses_confined_private_index_and_rejects_policy_violations() {
    use noko_clock::Clock;
    use noko_gitexec::{CommitBinding, CommitInput, GitInvocation, PreparePolicy, prepare_commit};
    for scenario in [
        "ok",
        "filter",
        "identity",
        "wrong_noreply",
        "outside",
        "tracked_deletion",
        "untracked_deletion",
        "symlink",
        "traversal",
    ] {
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
                if scenario == "identity" {
                    b"Name <private@example.invalid> 1700000000 +0000\n".to_vec()
                } else if scenario == "wrong_noreply" {
                    b"Name <other@users.noreply.github.com> 1700000000 +0000\n".to_vec()
                } else {
                    b"Name <123+name@users.noreply.github.com> 1700000000 +0000\n".to_vec()
                }
            } else if args.iter().any(|x| x == "commit-tree") {
                assert_eq!(spec.stdin.as_deref(), Some(&b"approved message\n"[..]));
                assert!(spec.env.iter().any(|(k, _)| k == "GIT_AUTHOR_EMAIL"));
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
        let result = prepare_commit(
            &invocation,
            &store,
            &binding,
            &input,
            &"f".repeat(32),
            &PreparePolicy {
                verified_owner_noreply: Some("123+name@users.noreply.github.com"),
                environment: &[],
            },
            &mut run,
        );
        if matches!(scenario, "ok" | "tracked_deletion") {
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
        assert!(
            fs::read_dir(store.path().join("tmp"))
                .unwrap()
                .next()
                .is_none()
        );
    }
}

#[test]
fn ref_cas_uses_expected_old_oid_and_treats_effect_failures_as_ambiguous() {
    use noko_clock::Clock;
    use noko_gitexec::{CommitBinding, CommitError, CommitInput, CommitJournal, GitInvocation};
    let fixture = fixture();
    let repository = synthetic_repository(&fixture);
    let executable = TrustedGitExecutable::admit(&fixture.path().join("discovery-git")).unwrap();
    let state_root =
        noko_gitexec::GitStateRoot::open(&fixture.path().join("discovery-state"), &[]).unwrap();
    let store = state_root.store(&repository, &[]).unwrap();
    let hooks = store.empty_hooks().unwrap();
    let invocation = GitInvocation {
        git: &executable,
        repository: &repository,
        empty_hooks: &hooks,
        store: &store,
        deadline: noko_clock::SystemClock.now(),
    };
    let mut journal = CommitJournal {
        schema_version: 2,
        binding: CommitBinding {
            repository: "repo".into(),
            workflow_id: "workflow".into(),
            step_id: "step".into(),
            route: "commit".into(),
            chain_id: "b".repeat(64),
            workflow_execution_id: "workflow".into(),
            step_execution_id: "step".into(),
            attempt: 1,
            capability_digest: "a".repeat(64),
        },
        input: CommitInput {
            files: vec!["file".into()],
            message: "message".into(),
        },
        input_digest: "a".repeat(64),
        original_index_digest: "b".repeat(64),
        prepared_index_digest: "c".repeat(64),
        tree: "d".repeat(40),
        parent: "e".repeat(40),
        candidate: "f".repeat(40),
        branch: "refs/heads/task".into(),
        operation_token: "a".repeat(32),
    };
    for uncertain in [false, true] {
        let mut discovery = mock(&repository.paths);
        let mut updates = 0;
        let mut run = |spec: noko_procrun::CommandSpec| {
            if spec.args.iter().any(|x| x == "update-ref") {
                updates += 1;
                assert_eq!(
                    &spec.args[spec.args.len() - 8..],
                    &[
                        "-c",
                        "core.logAllRefUpdates=true",
                        "update-ref",
                        "--create-reflog",
                        "-m",
                        &format!("noko-finalization:{}", journal.operation_token),
                        "--stdin",
                        "-z"
                    ]
                );
                let expected = format!(
                    "start\0option no-deref\0symref-verify HEAD\0{}\0option no-deref\0update {}\0{}\0{}\0prepare\0commit\0",
                    journal.branch, journal.branch, journal.candidate, journal.parent
                );
                assert_eq!(spec.stdin.as_deref(), Some(expected.as_bytes()));
                Ok(noko_procrun::RunResult {
                    exit_code: i32::from(uncertain),
                    ..Default::default()
                })
            } else {
                discovery(spec)
            }
        };
        let result = noko_gitexec::attempt_ref_cas(&invocation, &journal, &[], &mut run);
        if uncertain {
            assert!(matches!(result, Err(CommitError::Ambiguous)));
        } else {
            assert!(result.is_ok());
        }
        assert_eq!(updates, 1);
    }
    let subject = format!("noko-finalization:{}", journal.operation_token);
    let framed = |oid: &str, message: &str| format!("{oid}\0{message}\0").into_bytes();
    let mut buried = framed(&journal.parent, "ordinary");
    buried.extend(framed(&journal.candidate, &subject));
    let samples = vec![
        (buried, Some(true)),
        (framed(&journal.candidate, "wrong"), Some(false)),
        (framed(&journal.parent, &subject), Some(false)),
        (b"missing-nul".to_vec(), None),
        (vec![0xff, 0], None),
        (framed(&journal.candidate, &subject).repeat(65), None),
    ];
    for (output, expected) in samples {
        let mut discovery = mock(&repository.paths);
        let mut run = |spec: noko_procrun::CommandSpec| {
            if spec.args.iter().any(|x| x == "log") {
                assert_eq!(
                    &spec.args[spec.args.len() - 8..],
                    &[
                        "log",
                        "-g",
                        "-n",
                        "64",
                        "-z",
                        "--format=%H%x00%gs",
                        &journal.branch,
                        "--"
                    ]
                );
                Ok(noko_procrun::RunResult {
                    stdout: output.clone(),
                    ..Default::default()
                })
            } else {
                discovery(spec)
            }
        };
        let result = noko_gitexec::observe_reflog(&invocation, &journal, &[], &mut run);
        match expected {
            Some(value) => assert_eq!(result.unwrap(), value),
            None => assert!(matches!(result, Err(CommitError::Ambiguous))),
        }
    }
    journal.branch = "refs/heads/-bad..ref".into();
    let mut run = |_| panic!("invalid branch must fail before custody");
    assert!(matches!(
        noko_gitexec::attempt_ref_cas(&invocation, &journal, &[], &mut run),
        Err(CommitError::Binding)
    ));
}

#[test]
fn production_backend_observes_and_synchronizes_using_git_commands() {
    use noko_clock::Clock;
    use noko_gitexec::{
        CommitBackend, CommitBinding, CommitInput, CommitJournal, GitCommitBackend, GitInvocation,
        IndexState, PreparePolicy,
    };
    let fixture = fixture();
    let repository = synthetic_repository(&fixture);
    let executable = TrustedGitExecutable::admit(&fixture.path().join("discovery-git")).unwrap();
    let state_root =
        noko_gitexec::GitStateRoot::open(&fixture.path().join("backend-state"), &[]).unwrap();
    let store = state_root.store(&repository, &[]).unwrap();
    let other_root =
        noko_gitexec::GitStateRoot::open(&fixture.path().join("other-state"), &[]).unwrap();
    let other = other_root.store(&repository, &[]).unwrap();
    let hooks = store.empty_hooks().unwrap();
    let journal = CommitJournal {
        schema_version: 2,
        binding: CommitBinding {
            repository: "repo".into(),
            workflow_id: "workflow".into(),
            step_id: "step".into(),
            route: "commit".into(),
            chain_id: "b".repeat(64),
            workflow_execution_id: "workflow".into(),
            step_execution_id: "step".into(),
            attempt: 1,
            capability_digest: "a".repeat(64),
        },
        input: CommitInput {
            files: vec!["file".into()],
            message: "message".into(),
        },
        input_digest: "a".repeat(64),
        original_index_digest: "b".repeat(64),
        prepared_index_digest: "c".repeat(64),
        tree: "d".repeat(40),
        parent: "e".repeat(40),
        candidate: "f".repeat(40),
        branch: "refs/heads/task".into(),
        operation_token: "a".repeat(32),
    };
    let mut discovery = mock(&repository.paths);
    let conflicting = std::cell::Cell::new(false);
    let symbolic = std::cell::Cell::new(false);
    let mut synchronized = false;
    let mut read_tree = 0;
    let mut run = |spec: noko_procrun::CommandSpec| {
        if spec.stdout_limit == Some(4096) {
            return discovery(spec);
        }
        assert!(!spec.env.iter().any(|(key, _)| key == "GIT_INDEX_FILE"));
        let args = &spec.args;
        let mut out = noko_procrun::RunResult::default();
        if args.iter().any(|a| a == "symbolic-ref") {
            if args.last().unwrap() == "HEAD" {
                out.stdout = format!("{}\n", journal.branch).into_bytes();
            } else if symbolic.get() {
                out.stdout = b"refs/heads/other\n".to_vec();
            } else {
                out.exit_code = 1;
            }
        } else if args.iter().any(|a| a == "log") {
            out.stdout = format!(
                "{}\0noko-finalization:{}\0",
                journal.candidate, journal.operation_token
            )
            .into_bytes();
        } else if args.iter().any(|a| a == "cat-file") {
            out.stdout = b"commit\n".to_vec();
        } else if args.iter().any(|a| a == "config") {
            out.stdout = b"false\n".to_vec();
        } else if args.iter().any(|a| a == "ls-files") {
            out.stdout = b"H file\0".to_vec();
        } else if args.iter().any(|a| a == "diff-index") {
            if (args.iter().any(|a| a == &journal.candidate) && !synchronized)
                || (args.iter().any(|a| a == &journal.parent) && conflicting.get())
            {
                out.stdout = b"file\0".to_vec();
            }
        } else if args.iter().any(|a| a == "read-tree") {
            assert_eq!(
                &args[args.len() - 5..],
                &["read-tree", "-m", "-i", &journal.parent, &journal.candidate]
            );
            assert!(!args.iter().any(|a| a == "-u"));
            synchronized = true;
            read_tree += 1;
        } else if args.iter().any(|a| a == "rev-parse") {
            let last = args.last().unwrap();
            if last == "--shared-index-path" {
                out.stdout = b"\n".to_vec();
            } else if last.ends_with("^{tree}") {
                out.stdout = format!("{}\n", journal.tree).into_bytes();
            } else if last.ends_with("^@") {
                out.stdout = format!("{}\n", journal.parent).into_bytes();
            } else {
                out.stdout = format!("{}\n", journal.candidate).into_bytes();
            }
        } else {
            panic!("unexpected synthetic command: {args:?}");
        }
        Ok(out)
    };
    let invocation = GitInvocation {
        git: &executable,
        repository: &repository,
        empty_hooks: &hooks,
        store: &store,
        deadline: noko_clock::SystemClock.now(),
    };
    let mut unexpected = |_| panic!("mismatched store must refuse before invoking Git");
    let mut mismatched = GitCommitBackend {
        invocation: GitInvocation {
            store: &other,
            ..invocation
        },
        store: &store,
        policy: PreparePolicy {
            verified_owner_noreply: None,
            environment: &[],
        },
        run: &mut unexpected,
    };
    assert!(mismatched.check_store(&store).is_err());
    assert!(mismatched.observe(&journal).is_err());
    let invocation = GitInvocation {
        store: &store,
        ..mismatched.invocation
    };
    let mut backend = GitCommitBackend {
        invocation,
        store: &store,
        policy: PreparePolicy {
            verified_owner_noreply: None,
            environment: &[],
        },
        run: &mut run,
    };
    assert!(backend.check_store(&other).is_err());
    backend.check_store(&store).unwrap();
    assert_eq!(
        backend.observe(&journal).unwrap().index,
        IndexState::Compatible
    );
    conflicting.set(true);
    assert_eq!(
        backend.observe(&journal).unwrap().index,
        IndexState::Conflict
    );
    conflicting.set(false);
    symbolic.set(true);
    assert!(backend.observe(&journal).is_err());
    symbolic.set(false);
    fs::write(repository.paths.git_dir.join("index.lock"), b"foreign").unwrap();
    assert!(backend.observe(&journal).is_err());
    assert_eq!(
        fs::read(repository.paths.git_dir.join("index.lock")).unwrap(),
        b"foreign"
    );
    fs::remove_file(repository.paths.git_dir.join("index.lock")).unwrap();
    backend.sync_index(&journal).unwrap();
    assert_eq!(
        backend.observe(&journal).unwrap().index,
        IndexState::AtCandidate
    );
    assert_eq!(read_tree, 1);
}
