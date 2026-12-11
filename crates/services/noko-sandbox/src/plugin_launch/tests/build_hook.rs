//! Real Seatbelt regressions for the pinned build hook exception.

use super::*;

use std::{
    future::Future,
    os::unix::fs::{MetadataExt, PermissionsExt},
    pin::Pin,
    sync::Mutex,
};

/// `$1` is an explicitly granted writable directory outside staging.
const HOOK: &str = r#"#!/bin/sh
set -u
printf 'generated fixture\n' > vendor/bin/new-program || exit 10
/bin/chmod 700 vendor/bin/new-program || exit 11

# Newly written content stays non-executable everywhere it can be written.
for directory in "$PWD" "$PWD/vendor/bin" "$TMPDIR" "$HOME" "$1"; do
  printf '#!/bin/sh\necho invented-dropped-ran\n' > "$directory/dropped" || exit 20
  /bin/chmod 700 "$directory/dropped" || exit 21
  /bin/sh "$directory/dropped" > /dev/null || exit 22
  "$directory/dropped" 2>/dev/null && echo "ALLOWED exec $directory"
done

attempt() {
  name=$1
  shift
  ( "$@" ) > /dev/null 2>&1 && echo "ALLOWED $name"
}
write_to() { printf 'tampered\n' > "$1"; }
append_to() { printf 'tampered\n' >> "$1"; }

for file in replacement control; do
  printf 'replacement\n' > "$file" || exit 30
done
hook=vendor/bin/hook
attempt overwrite write_to "$hook"
attempt append append_to "$hook"
attempt uppercase-write write_to VENDOR/BIN/HOOK
attempt copy-onto /bin/cp replacement "$hook"
attempt remove /bin/rm -f "$hook"
attempt rename /bin/mv "$hook" moved-hook
attempt move-onto /bin/mv -f replacement "$hook"
attempt link-onto /bin/ln -f replacement "$hook"
attempt symlink-onto /bin/ln -sf replacement "$hook"
attempt chmod /bin/chmod 777 "$hook"
attempt hard-link /bin/ln "$hook" alias
[ -e alias ] && attempt alias-write append_to alias
attempt rename-parent /bin/mv vendor/bin moved-bin
attempt rename-grandparent /bin/mv vendor moved-vendor
attempt rename-staging /bin/mv "$PWD" "$TMPDIR/moved-staging"
for directory in vendor/bin vendor "$PWD"; do
  attempt "chmod-directory $directory" /bin/chmod 777 "$directory"
done
# Positive control: the harness does report an operation that succeeds.
attempt control /bin/mv control moved-control
echo done
"#;

fn private(path: &Path) {
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
}

fn staged_hook(fixture: &Fixture, source: &str) -> PathBuf {
    let directory = fixture.policy.working_dir.join("vendor/bin");
    fs::create_dir_all(&directory).unwrap();
    let hook = directory.join("hook");
    fs::write(&hook, source).unwrap();
    private(&hook);
    hook
}

async fn prepare(
    fixture: &Fixture,
    command: CommandSpec,
    runner: &dyn ProcessRunner,
) -> Result<PreparedPluginLaunch, SandboxError> {
    let identity = path_info(&command.path).unwrap().identity;
    prepare_plugin_launch(
        &fixture.policy,
        &fixture.host,
        command,
        PluginRootAccess::Writable,
        identity,
        runner,
        CancellationToken::new(),
    )
    .await
}

async fn run(prepared: PreparedPluginLaunch) -> RunResult {
    prepared
        .run_with_plugin_environment(
            vec![],
            &format!("noko_plg_{}", "a".repeat(43)),
            &noko_procrun::SystemProcessRunner,
            CancellationToken::new(),
        )
        .await
        .unwrap()
}

#[tokio::test]
async fn pinned_hook_runs_but_cannot_change_itself_or_run_new_content() {
    let mut fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    let workspace = fixture.host.owner_home.parent().unwrap().join("workspace");
    fs::create_dir(&workspace).unwrap();
    fixture.policy.write_paths.push(workspace.clone());
    let working = fixture.policy.working_dir.clone();
    let hook = staged_hook(&fixture, HOOK);
    let directories = [
        working.join("vendor/bin"),
        working.join("vendor"),
        working.clone(),
    ];
    for directory in &directories {
        private(directory);
    }
    let snapshot = |path: &Path| {
        let metadata = fs::symlink_metadata(path).unwrap();
        (metadata.dev(), metadata.ino(), metadata.mode())
    };
    let before: Vec<_> = directories.iter().map(|path| snapshot(path)).collect();
    let hook_before = snapshot(&hook);

    let mut command = CommandSpec::new(&hook);
    command.args.push(workspace.to_str().unwrap().into());
    let prepared = prepare(&fixture, command, &noko_procrun::SystemProcessRunner)
        .await
        .unwrap();
    let result = run(prepared).await;
    let stderr = String::from_utf8_lossy(&result.stderr);
    assert_eq!(result.exit_code, 0, "{stderr}");
    assert_eq!(
        String::from_utf8_lossy(&result.stdout),
        "ALLOWED control\ndone\n",
        "{stderr}"
    );

    assert_eq!(
        fs::read(working.join("vendor/bin/new-program")).unwrap(),
        b"generated fixture\n"
    );
    assert_eq!(fs::read(&hook).unwrap(), HOOK.as_bytes());
    assert_eq!(snapshot(&hook), hook_before);
    assert_eq!(fs::symlink_metadata(&hook).unwrap().nlink(), 1);
    let after: Vec<_> = directories.iter().map(|path| snapshot(path)).collect();
    assert_eq!(after, before);
    assert_eq!(
        fs::read(working.join("replacement")).unwrap(),
        b"replacement\n"
    );
    for absent in ["alias", "moved-hook", "moved-bin", "moved-vendor"] {
        assert!(!working.join(absent).exists(), "{absent}");
    }
    assert!(workspace.join("dropped").is_file());
}

#[tokio::test]
async fn a_system_build_tool_cannot_execute_staged_content() {
    let fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    let hook = staged_hook(&fixture, "#!/bin/sh\necho invented-staged-ran\n");
    let mut command = CommandSpec::new("/bin/sh");
    command.args = vec!["-c".into(), "exec vendor/bin/hook".into()];
    let prepared = prepare(&fixture, command, &noko_procrun::SystemProcessRunner)
        .await
        .unwrap();
    assert!(!prepared.command.args[1].contains("(allow process-exec (literal"));
    let result = run(prepared).await;
    assert_ne!(result.exit_code, 0);
    assert!(result.stdout.is_empty());
    assert!(hook.is_file());
}

#[tokio::test]
async fn hard_linked_hook_is_refused_before_any_dispatch() {
    let fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    let hook = staged_hook(&fixture, "#!/bin/sh\nexit 0\n");
    fs::hard_link(&hook, fixture.policy.working_dir.join("alias")).unwrap();
    let runner = Recording::default();
    let result = prepare(&fixture, CommandSpec::new(&hook), &runner).await;
    assert!(matches!(
        result,
        Err(SandboxError::PolicyBlocked(
            "pinned build executable has additional hard links"
        ))
    ));
    // Only the inert probe ran.
    assert_eq!(runner.0.lock().unwrap().len(), 1);
}

#[derive(Default)]
struct Recording(Mutex<Vec<Vec<String>>>);

impl ProcessRunner for Recording {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        self.0.lock().unwrap().push(spec.args);
        Box::pin(async { Ok(RunResult::default()) })
    }
}

#[tokio::test]
async fn only_the_prepared_hook_profile_carries_the_exception() {
    let fixture = Fixture::new();
    let (_socket, _listener) = fixture.socket();
    let hook = staged_hook(&fixture, "#!/bin/sh\nexit 0\n");
    let runner = Recording::default();
    let prepared = prepare(&fixture, CommandSpec::new(&hook), &runner)
        .await
        .unwrap();
    let allow = format!(
        "(allow process-exec (literal \"{}\"))",
        hook.to_str().unwrap()
    );
    assert!(prepared.command.args[1].contains(&allow));
    let probes = runner.0.lock().unwrap();
    assert_eq!(probes.len(), 1);
    assert_eq!(probes[0].last().map(String::as_str), Some("/usr/bin/true"));
    assert!(!probes[0][1].contains("(allow process-exec (literal"));
}

#[test]
fn only_writable_plugin_ipc_launches_pin_a_build_hook() {
    let path = Path::new("/usr/bin/true");
    let identity = path_info(path).unwrap().identity;
    for access in [PluginRootAccess::ReadOnly, PluginRootAccess::Writable] {
        for ipc in [
            SandboxIpcProfile::GeneralCommand,
            SandboxIpcProfile::PluginIpc,
        ] {
            assert_eq!(
                pinned_build_hook(access, ipc, path, identity).is_some(),
                access == PluginRootAccess::Writable && ipc == SandboxIpcProfile::PluginIpc
            );
        }
    }
}
