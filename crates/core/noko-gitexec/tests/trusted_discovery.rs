#![cfg(unix)]
use noko_clock::Clock;
use noko_gitexec::{
    ConfigBinding, FinalizationStore, RepositoryIdentity, RepositoryLayout, RepositoryPaths,
    TrustedGitExecutable,
};
use noko_procrun::{CommandSpec, RunResult};
use std::{fs, os::unix::fs::PermissionsExt, path::Path};

fn setup() -> (
    tempfile::TempDir,
    RepositoryPaths,
    TrustedGitExecutable,
    FinalizationStore,
) {
    let workspace = Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap();
    let tmp = tempfile::tempdir_in(workspace.join("target")).unwrap();
    let top = tmp.path().join("work");
    let git_dir = top.join(".git");
    fs::create_dir_all(git_dir.join("objects/info")).unwrap();
    fs::create_dir_all(git_dir.join("info")).unwrap();
    fs::create_dir_all(git_dir.join("refs/heads")).unwrap();
    fs::write(git_dir.join("HEAD"), "ref: refs/heads/main\n").unwrap();
    fs::write(git_dir.join("index"), "index").unwrap();
    fs::write(
        git_dir.join("config"),
        "[core]\nrepositoryformatversion=0\nbare=false\n",
    )
    .unwrap();
    let executable = tmp.path().join("fake-git");
    fs::write(&executable, "fixture").unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    let git = TrustedGitExecutable::admit(&executable).unwrap();
    let store = FinalizationStore::open(&tmp.path().join("state"), &top, &[]).unwrap();
    let paths = RepositoryPaths {
        top_level: top,
        git_dir: git_dir.clone(),
        common_dir: git_dir.clone(),
        objects: git_dir.join("objects"),
        index: git_dir.join("index"),
        object_format: "sha1".into(),
    };
    (tmp, paths, git, store)
}
fn output(spec: &CommandSpec, paths: &RepositoryPaths) -> RunResult {
    assert_eq!(spec.args.last().unwrap(), "--show-object-format");
    let value = format!(
        "{}\n{}\n{}\n{}\n{}\n{}",
        paths.top_level.display(),
        paths.git_dir.display(),
        paths.common_dir.display(),
        paths.objects.display(),
        paths.index.display(),
        paths.object_format
    );
    RunResult {
        stdout: format!("{value}\n").into_bytes(),
        ..Default::default()
    }
}
#[test]
fn trusted_discovery_confines_and_revalidates() {
    let (_tmp, paths, git, store) = setup();
    let layout = RepositoryLayout::admit(&paths.top_level, &paths.common_dir).unwrap();
    let config = ConfigBinding::admit(&layout).unwrap();
    let hooks = store.empty_hooks().unwrap();
    let mut count = 0;
    let mut run = |spec: CommandSpec| {
        let mut expected = vec![
            "--no-replace-objects".to_owned(),
            "--git-dir".into(),
            paths.git_dir.to_str().unwrap().into(),
            "--work-tree".into(),
            paths.top_level.to_str().unwrap().into(),
        ];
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
            "commit.gpgSign=false",
            "tag.gpgSign=false",
            "credential.interactive=never",
            "http.proxy=",
            "http.extraHeader=",
            "http.cookieFile=",
            "core.pager=cat",
        ] {
            expected.extend(["-c".into(), setting.into()]);
        }
        expected.extend([
            "-c".into(),
            format!(
                "core.hooksPath={}",
                _tmp.path().join("state/empty-hooks").display()
            ),
            "-c".into(),
            "core.fsmonitor=false".into(),
            "rev-parse".into(),
            "--path-format=absolute".into(),
        ]);
        expected.extend(
            [
                "--show-toplevel",
                "--absolute-git-dir",
                "--git-common-dir",
                "--git-path",
                "objects",
                "--git-path",
                "index",
                "--show-object-format",
            ]
            .into_iter()
            .map(str::to_owned),
        );
        count += 1;
        assert!(!spec.inherit_env);
        assert_eq!(spec.dir.as_deref(), Some(paths.top_level.as_path()));
        assert_eq!(spec.args, expected);
        assert_eq!(
            spec.env,
            vec![
                ("GIT_CONFIG_NOSYSTEM".into(), "1".into()),
                ("GIT_CONFIG_GLOBAL".into(), "/dev/null".into()),
                ("GIT_TERMINAL_PROMPT".into(), "0".into()),
                (
                    "GIT_CEILING_DIRECTORIES".into(),
                    paths.top_level.parent().unwrap().to_str().unwrap().into()
                ),
                ("GIT_ATTR_NOSYSTEM".into(), "1".into()),
                ("GIT_NO_REPLACE_OBJECTS".into(), "1".into()),
            ]
        );
        Ok(output(&spec, &paths))
    };
    let identity = RepositoryIdentity::discover_trusted(
        &layout,
        &config,
        &git,
        &hooks,
        noko_clock::SystemClock.now(),
        &mut run,
    )
    .unwrap();
    assert_eq!(count, 2);
    identity.require_current().unwrap();
    fs::write(paths.git_dir.join("config"), "[include]\npath=bad\n").unwrap();
    assert!(identity.require_current().is_err());
    let mut calls = 0;
    let mut never = |_spec| {
        calls += 1;
        Ok(RunResult::default())
    };
    assert!(
        RepositoryIdentity::discover_trusted(
            &layout,
            &config,
            &git,
            &hooks,
            noko_clock::SystemClock.now(),
            &mut never
        )
        .is_err()
    );
    assert_eq!(calls, 0);
}
#[test]
fn trusted_discovery_rejects_drift_and_wrong_results() {
    let (_tmp, paths, git, store) = setup();
    let layout = RepositoryLayout::admit(&paths.top_level, &paths.common_dir).unwrap();
    let config = ConfigBinding::admit(&layout).unwrap();
    let hooks = store.empty_hooks().unwrap();
    let mut drift = |spec: CommandSpec| {
        fs::write(paths.git_dir.join("config"), "[core]\nbare=false\n").unwrap();
        Ok(output(&spec, &paths))
    };
    assert!(
        RepositoryIdentity::discover_trusted(
            &layout,
            &config,
            &git,
            &hooks,
            noko_clock::SystemClock.now(),
            &mut drift
        )
        .is_err()
    );
    let config = ConfigBinding::admit(&layout).unwrap();
    let mut wrong = |spec: CommandSpec| {
        let mut result = output(&spec, &paths);
        let text = String::from_utf8(result.stdout).unwrap();
        let mut lines: Vec<_> = text.lines().collect();
        lines[1] = paths.top_level.to_str().unwrap();
        result.stdout = format!("{}\n", lines.join("\n")).into_bytes();
        Ok(result)
    };
    assert!(matches!(
        RepositoryIdentity::discover_trusted(
            &layout,
            &config,
            &git,
            &hooks,
            noko_clock::SystemClock.now(),
            &mut wrong
        ),
        Err(noko_fsafe::FsafeError::IdentityChanged)
    ));
}

#[test]
fn trusted_discovery_detects_identical_config_replacement_and_layout_drift() {
    for replace_config in [true, false] {
        let (_tmp, paths, git, store) = setup();
        let layout = RepositoryLayout::admit(&paths.top_level, &paths.common_dir).unwrap();
        let config = ConfigBinding::admit(&layout).unwrap();
        let hooks = store.empty_hooks().unwrap();
        let mut calls = 0;
        let mut drift = |spec: CommandSpec| {
            calls += 1;
            let target = paths
                .git_dir
                .join(if replace_config { "config" } else { "HEAD" });
            let replacement = paths.git_dir.join("replacement");
            fs::write(&replacement, fs::read(&target).unwrap()).unwrap();
            fs::rename(replacement, target).unwrap();
            Ok(output(&spec, &paths))
        };
        assert!(
            RepositoryIdentity::discover_trusted(
                &layout,
                &config,
                &git,
                &hooks,
                noko_clock::SystemClock.now(),
                &mut drift
            )
            .is_err()
        );
        assert_eq!(calls, 1);
    }
}

#[test]
fn bootstrap_discovers_and_binds_regular_and_linked_worktrees() {
    for linked in [false, true] {
        let (tmp, mut paths, git, _) = setup();
        if linked {
            let common = tmp.path().join("common");
            fs::rename(&paths.git_dir, &common).unwrap();
            let per_worktree = common.join("worktrees/linked");
            fs::create_dir_all(&per_worktree).unwrap();
            fs::write(
                paths.top_level.join(".git"),
                format!("gitdir: {}\n", per_worktree.display()),
            )
            .unwrap();
            fs::write(
                per_worktree.join("gitdir"),
                format!("{}\n", paths.top_level.join(".git").display()),
            )
            .unwrap();
            fs::write(per_worktree.join("commondir"), "../..\n").unwrap();
            fs::write(per_worktree.join("HEAD"), "ref: refs/heads/main\n").unwrap();
            fs::write(per_worktree.join("index"), "index").unwrap();
            paths.git_dir = per_worktree;
            paths.common_dir = common;
            paths.objects = paths.common_dir.join("objects");
            paths.index = paths.git_dir.join("index");
        }
        let layout = RepositoryLayout::admit(&paths.top_level, &paths.common_dir).unwrap();
        let config = ConfigBinding::admit(&layout).unwrap();
        let root =
            noko_gitexec::GitStateRoot::open(&tmp.path().join("bootstrap-state"), &[]).unwrap();
        let bootstrap = root.bootstrap(&layout, &config, &[], || false).unwrap();
        let mut count = 0;
        let mut runner = |spec: CommandSpec| {
            count += 1;
            let graft = spec
                .env
                .iter()
                .find(|(key, _)| key == "GIT_GRAFT_FILE")
                .unwrap();
            assert!(Path::new(&graft.1).ends_with("empty-grafts"));
            assert_eq!(fs::read(&graft.1).unwrap(), b"");
            assert!(
                spec.args
                    .iter()
                    .any(|arg| arg.contains("core.hooksPath=") && arg.ends_with("empty-hooks"))
            );
            Ok(output(&spec, &paths))
        };
        let (identity, store) = bootstrap
            .discover(&git, noko_clock::SystemClock.now(), &mut runner)
            .unwrap();
        assert_eq!(count, 2);
        assert_eq!(identity.paths, paths);
        assert_eq!(root.store(&identity, &[]).unwrap().path(), store.path());
    }
}

#[test]
fn bootstrap_rejects_foreign_config_cancellation_failures_and_drift() {
    let (tmp, paths, git, _) = setup();
    let layout = RepositoryLayout::admit(&paths.top_level, &paths.common_dir).unwrap();
    let config = ConfigBinding::admit(&layout).unwrap();
    let root = noko_gitexec::GitStateRoot::open(&tmp.path().join("bootstrap-state"), &[]).unwrap();
    assert!(root.bootstrap(&layout, &config, &[], || true).is_err());
    let (_other_tmp, other, _, _) = setup();
    let other_layout = RepositoryLayout::admit(&other.top_level, &other.common_dir).unwrap();
    let foreign = ConfigBinding::admit(&other_layout).unwrap();
    assert!(root.bootstrap(&layout, &foreign, &[], || false).is_err());
    assert!(
        root.bootstrap(&layout, &config, &[tmp.path().to_owned()], || false)
            .is_err()
    );
    let bootstrap = root.bootstrap(&layout, &config, &[], || false).unwrap();
    let mut failed = |_spec| Err(noko_fsafe::FsafeError::InvalidPath);
    assert!(
        bootstrap
            .discover(&git, noko_clock::SystemClock.now(), &mut failed)
            .is_err()
    );
    let bootstrap = root.bootstrap(&layout, &config, &[], || false).unwrap();
    let mut wrong = |spec: CommandSpec| {
        let mut result = output(&spec, &paths);
        let text = String::from_utf8(result.stdout).unwrap();
        let mut lines: Vec<_> = text.lines().collect();
        lines[2] = other.common_dir.to_str().unwrap();
        result.stdout = format!("{}\n", lines.join("\n")).into_bytes();
        Ok(result)
    };
    assert!(matches!(
        bootstrap.discover(&git, noko_clock::SystemClock.now(), &mut wrong),
        Err(noko_gitexec::StoreError::Filesystem(
            noko_fsafe::FsafeError::IdentityChanged
        ))
    ));
    let bootstrap = root.bootstrap(&layout, &config, &[], || false).unwrap();
    let mut drift = |spec: CommandSpec| {
        let graft = spec
            .env
            .iter()
            .find(|(key, _)| key == "GIT_GRAFT_FILE")
            .unwrap();
        fs::write(&graft.1, b"drift").unwrap();
        Ok(output(&spec, &paths))
    };
    assert!(
        bootstrap
            .discover(&git, noko_clock::SystemClock.now(), &mut drift)
            .is_err()
    );
    assert!(root.bootstrap(&layout, &config, &[], || false).is_err());
}

#[test]
fn bootstrap_cancellation_interrupts_contended_initial_lock() {
    let (tmp, paths, git, _) = setup();
    let layout = RepositoryLayout::admit(&paths.top_level, &paths.common_dir).unwrap();
    let config = ConfigBinding::admit(&layout).unwrap();
    let root = noko_gitexec::GitStateRoot::open(&tmp.path().join("bootstrap-state"), &[]).unwrap();
    let bootstrap = root.bootstrap(&layout, &config, &[], || false).unwrap();
    let mut runner = |spec: CommandSpec| Ok(output(&spec, &paths));
    let (_, store) = bootstrap
        .discover(&git, noko_clock::SystemClock.now(), &mut runner)
        .unwrap();
    let _lock = store.lock().unwrap();
    let mut polls = 0;
    let result = root.bootstrap(&layout, &config, &[], || {
        polls += 1;
        polls >= 3
    });
    assert!(result.is_err());
    assert_eq!(polls, 3);
}

#[test]
fn bootstrap_custody_survives_failed_discovery_until_last_clone_drops() {
    let (tmp, paths, git, _) = setup();
    let layout = RepositoryLayout::admit(&paths.top_level, &paths.common_dir).unwrap();
    let config = ConfigBinding::admit(&layout).unwrap();
    let root = noko_gitexec::GitStateRoot::open(&tmp.path().join("bootstrap-state"), &[]).unwrap();
    let bootstrap = root.bootstrap(&layout, &config, &[], || false).unwrap();
    let custody = bootstrap.custody();
    let retained = custody.clone();
    let mut failed = |_spec| Err(noko_fsafe::FsafeError::InvalidPath);
    assert!(
        bootstrap
            .discover(&git, noko_clock::SystemClock.now(), &mut failed)
            .is_err()
    );
    drop(custody);
    let mut polls = 0;
    assert!(
        root.bootstrap(&layout, &config, &[], || {
            polls += 1;
            polls >= 3
        })
        .is_err()
    );
    assert_eq!(polls, 3);
    drop(retained);
    assert!(root.bootstrap(&layout, &config, &[], || false).is_ok());
}

#[test]
fn bootstrap_custody_is_store_specific_and_releases_after_success() {
    let (tmp, paths, git, _) = setup();
    let (_other_tmp, other, _, _) = setup();
    let layout = RepositoryLayout::admit(&paths.top_level, &paths.common_dir).unwrap();
    let config = ConfigBinding::admit(&layout).unwrap();
    let other_layout = RepositoryLayout::admit(&other.top_level, &other.common_dir).unwrap();
    let other_config = ConfigBinding::admit(&other_layout).unwrap();
    let root = noko_gitexec::GitStateRoot::open(&tmp.path().join("bootstrap-state"), &[]).unwrap();
    let bootstrap = root.bootstrap(&layout, &config, &[], || false).unwrap();
    let custody = bootstrap.custody();
    let other_bootstrap = root
        .bootstrap(&other_layout, &other_config, &[], || false)
        .unwrap();
    drop(other_bootstrap);
    let mut runner = |spec: CommandSpec| Ok(output(&spec, &paths));
    let (identity, store) = bootstrap
        .discover(&git, noko_clock::SystemClock.now(), &mut runner)
        .unwrap();
    assert_eq!(identity.paths, paths);
    let mut polls = 0;
    assert!(
        root.bootstrap(&layout, &config, &[], || {
            polls += 1;
            polls >= 3
        })
        .is_err()
    );
    drop(custody);
    let lock = store.lock().unwrap();
    drop(lock);
    assert!(root.bootstrap(&layout, &config, &[], || false).is_ok());
}

#[test]
fn locked_discovery_retains_exact_store_lock_until_last_custody_drops() {
    let (tmp, paths, git, _) = setup();
    let layout = RepositoryLayout::admit(&paths.top_level, &paths.common_dir).unwrap();
    let config = ConfigBinding::admit(&layout).unwrap();
    let root = noko_gitexec::GitStateRoot::open(&tmp.path().join("bootstrap-state"), &[]).unwrap();
    let bootstrap = root.bootstrap(&layout, &config, &[], || false).unwrap();
    let custody = bootstrap.custody();
    let mut runner = |spec: CommandSpec| Ok(output(&spec, &paths));
    let locked = bootstrap
        .discover_locked(&git, noko_clock::SystemClock.now(), &mut runner)
        .unwrap();
    assert_eq!(locked.repository().paths, paths);
    let dir = noko_fsafe::Root::open(locked.store().path(), true, None).unwrap();
    let (file, _) = dir.open_lock_file("store.lock", 0o600).unwrap();
    let contender = noko_flock::LockFile::from_file(file);
    assert!(!contender.try_lock(noko_flock::LockMode::Exclusive).unwrap());
    drop(locked);
    assert!(!contender.try_lock(noko_flock::LockMode::Exclusive).unwrap());
    drop(custody);
    assert!(contender.try_lock(noko_flock::LockMode::Exclusive).unwrap());
}
