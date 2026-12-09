use super::*;

use std::os::unix::fs::symlink;

const WRITABLE: SandboxError =
    SandboxError::PolicyBlocked("child executable is inside a writable sandbox path");

fn staged_hook(root: &Path) -> PathBuf {
    let directory = root.join("vendor/bin");
    fs::create_dir_all(&directory).unwrap();
    let hook = directory.join("hook");
    executable_script(&hook);
    hook
}

fn pinned(path: &Path) -> PinnedBuildHook<'_> {
    PinnedBuildHook {
        path,
        identity: path_info(path).unwrap().identity,
    }
}

fn admitted(fixture: &Fixture) -> ValidatedPolicy {
    validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap()
}

fn check(fixture: &Fixture, hook: &Path) -> Result<bool, SandboxError> {
    require_program(hook, &admitted(fixture), Some(pinned(hook)))
}

#[test]
fn only_the_pinned_staged_executable_is_admitted() {
    let fixture = Fixture::new();
    let hook = staged_hook(&fixture.policy.working_dir);
    let sibling = hook.with_file_name("sibling");
    executable_script(&sibling);
    let policy = admitted(&fixture);
    assert_eq!(
        require_program(&hook, &policy, Some(pinned(&hook))),
        Ok(true)
    );
    // No pin, or a pin naming a different file, leaves the ordinary rules.
    assert_eq!(require_program(&hook, &policy, None), Err(WRITABLE));
    assert_eq!(
        require_program(&sibling, &policy, Some(pinned(&hook))),
        Err(WRITABLE)
    );
    let replaced = PinnedBuildHook {
        path: &hook,
        identity: pinned(&sibling).identity,
    };
    assert_eq!(
        require_program(&hook, &policy, Some(replaced)),
        Err(SandboxError::PolicyBlocked(
            "pinned build executable changed"
        ))
    );
}

#[test]
fn executables_outside_the_working_directory_get_no_exception() {
    let mut fixture = Fixture::new();
    let read = fixture.base.join("explicit-read");
    let explicit = fixture.base.join("explicit-write");
    fs::create_dir(&read).unwrap();
    fs::create_dir(&explicit).unwrap();
    fs::create_dir(fixture.host.state_dir.join("home")).unwrap();
    fs::create_dir(fixture.host.state_dir.join("tmp")).unwrap();
    fixture.policy.read_paths.push(read.clone());
    fixture.policy.write_paths.push(explicit.clone());
    for directory in [
        fixture.host.state_dir.clone(),
        fixture.host.state_dir.join("home"),
        fixture.host.state_dir.join("tmp"),
        explicit,
    ] {
        let program = directory.join("program");
        executable_script(&program);
        assert_eq!(check(&fixture, &program), Err(WRITABLE));
    }
    let program = read.join("program");
    executable_script(&program);
    assert_eq!(check(&fixture, &program), Ok(false));
    assert_eq!(check(&fixture, Path::new("/usr/bin/true")), Ok(false));
}

#[test]
fn other_write_grants_inside_staging_still_block_the_pinned_executable() {
    let mut fixture = Fixture::new();
    let working = fixture.policy.working_dir.clone();
    let hook = staged_hook(&working);
    let artifacts = working.join("artifacts");
    fs::create_dir(&artifacts).unwrap();

    for write in [
        working.join("vendor"),
        working.join("vendor/bin"),
        hook.clone(),
        fixture.base.clone(),
    ] {
        fixture.policy.write_paths = vec![write.clone()];
        // The base also holds the reserved host paths, so admission refuses it.
        let result = validate_sandbox_policy(&fixture.policy, &fixture.host)
            .and_then(|policy| require_program(&hook, &policy, Some(pinned(&hook))));
        assert!(result.is_err(), "{}", write.display());
        if write != fixture.base {
            assert_eq!(result, Err(WRITABLE), "{}", write.display());
        }
    }
    // A grant beside the executable, or naming staging itself, changes nothing.
    for write in [artifacts, working] {
        fixture.policy.write_paths = vec![write];
        assert_eq!(check(&fixture, &hook), Ok(true));
    }
}

#[test]
fn a_write_grant_containing_staging_blocks_the_pinned_executable() {
    let mut fixture = Fixture::new();
    let parent = fixture.base.join("parent");
    let working = parent.join("stage");
    fs::create_dir_all(&working).unwrap();
    fixture.policy.working_dir = working.clone();
    let hook = staged_hook(&working);
    assert_eq!(check(&fixture, &hook), Ok(true));
    fixture.policy.write_paths = vec![parent];
    assert_eq!(check(&fixture, &hook), Err(WRITABLE));
}

#[test]
fn private_runtime_directories_never_get_the_exception() {
    // Runtime state nested inside staging.
    let mut fixture = Fixture::new();
    let state = fixture.policy.working_dir.join("state");
    for path in [&state, &state.join("home"), &state.join("tmp")] {
        fs::create_dir(path).unwrap();
    }
    fixture.host.state_dir = state.clone();
    for directory in [state.clone(), state.join("home"), state.join("tmp")] {
        let program = directory.join("program");
        executable_script(&program);
        assert_eq!(check(&fixture, &program), Err(WRITABLE));
    }

    // Staging nested inside runtime state.
    let mut fixture = Fixture::new();
    for leaf in ["stage", "home", "tmp"] {
        let working = fixture.host.state_dir.join(leaf);
        fs::create_dir(&working).unwrap();
        fixture.policy.working_dir = working.clone();
        let hook = staged_hook(&working);
        assert_eq!(check(&fixture, &hook), Err(WRITABLE), "{leaf}");
    }
}

#[test]
fn hard_linked_and_non_canonical_executables_fail_closed() {
    let fixture = Fixture::new();
    let working = fixture.policy.working_dir.clone();
    let hook = staged_hook(&working);
    symlink("vendor", working.join("linked")).unwrap();
    let mut spellings = vec![
        format!("{}/vendor/../vendor/bin/hook", working.display()),
        format!("{}/vendor/./bin/hook", working.display()),
        format!("{}//vendor/bin/hook", working.display()),
        format!("{}/linked/bin/hook", working.display()),
    ];
    if cfg!(target_os = "macos") {
        spellings.push(format!("{}/vendor/bin/HOOK", working.display()));
    }
    let policy = admitted(&fixture);
    let identity = pinned(&hook).identity;
    for spelling in &spellings {
        let path = Path::new(spelling);
        assert!(
            require_program(path, &policy, Some(PinnedBuildHook { path, identity })).is_err(),
            "{spelling}"
        );
    }
    fs::hard_link(&hook, working.join("alias")).unwrap();
    assert_eq!(
        check(&fixture, &hook),
        Err(SandboxError::PolicyBlocked(
            "pinned build executable has additional hard links"
        ))
    );
}

#[test]
fn exception_rules_follow_exec_denies_and_precede_owner_denies() {
    let mut fixture = Fixture::new();
    let explicit = fixture.base.join("explicit-write");
    fs::create_dir(&explicit).unwrap();
    fixture.policy.write_paths.push(explicit);
    let working = fixture.policy.working_dir.clone();
    let hook = staged_hook(&working);
    let policy = admitted(&fixture);
    let base = render_seatbelt_profile(&policy).unwrap();
    let profile = render_profile(&policy, Some(&hook)).unwrap();

    let line = |operation: &str, path: &Path| {
        format!("({operation} (literal {}))", literal(path).unwrap())
    };
    let mut expected = vec![line("deny file-write*", &hook)];
    for directory in [
        &working.join("vendor/bin"),
        &working.join("vendor"),
        &working,
    ] {
        expected.push(line("deny file-write-unlink", directory));
        expected.push(line("deny file-write-mode", directory));
    }
    expected.push(line("allow process-exec", &hook));
    let block = format!("{}\n", expected.join("\n"));

    // The exception is one contiguous block; everything else is unchanged.
    assert_eq!(profile.replacen(&block, "", 1), base);
    let start = profile.find(&block).unwrap();
    assert!(start > profile.rfind("(deny process-exec (subpath ").unwrap());
    assert!(start > profile.rfind("(allow file-write* ").unwrap());
    assert!(start + block.len() <= profile.find("(deny file* (subpath ").unwrap());
    assert_eq!(base.matches("(allow process-exec").count(), 1);
    assert!(!base.contains("file-write-unlink"));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn general_runs_never_get_the_exception() {
    let fixture = Fixture::new();
    let hook = staged_hook(&fixture.policy.working_dir);
    let runner = NoSpawn(AtomicUsize::new(0));
    let result = run_seatbelt(
        &fixture.policy,
        &fixture.host,
        CommandSpec::new(&hook),
        &runner,
        CancellationToken::new(),
    )
    .await;
    assert!(matches!(
        result,
        Err(SeatbeltError::Policy(error)) if error == WRITABLE
    ));
    assert_eq!(runner.0.load(Ordering::SeqCst), 0);
    // The browser path shares this preparation entry point.
    assert!(matches!(
        prepare_invocation(
            &fixture.policy,
            &fixture.host,
            CommandSpec::new(&hook),
            PluginRootAccess::Writable,
        ),
        Err(error) if error == WRITABLE
    ));
}
