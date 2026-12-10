#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Output};

fn fixture(home: &Path, script: &str) -> tempfile::TempDir {
    fixture_with_command_options(home, script, "")
}

fn fixture_with_command_options(home: &Path, script: &str, options: &str) -> tempfile::TempDir {
    let source = tempfile::tempdir().unwrap();
    std::fs::create_dir(source.path().join("bin")).unwrap();
    let executable = source.path().join("bin/run");
    std::fs::write(&executable, script).unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::write(source.path().join("noko-plugin.toml"), format!("id='fixture'\nname='Fixture'\nversion='1.0.0'\n[[commands]]\nname='reader'\nexecutable='bin/run'\nflags=[]\n{options}\n")).unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "link"])
        .arg(source.path().canonicalize().unwrap())
        .env("HOME", home.canonicalize().unwrap())
        .env("NOKO_STATE_DIR", home.join("state"))
        .current_dir(home.canonicalize().unwrap())
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    if options.contains("cwd_access='write'") {
        use noko_plugin::{
            manifest::PluginId,
            registry::{PluginStore, PluginTrustTier},
        };
        let store = PluginStore::open(&home.canonicalize().unwrap().join(".noko/plugins")).unwrap();
        let id = PluginId::parse("fixture").unwrap();
        let executable = executable.canonicalize().unwrap();
        store
            .update(|snapshot| {
                let record = snapshot.get_mut(&id).unwrap();
                let digest = record.binary_digest(&executable).unwrap();
                record.set_binary_policy(
                    PluginTrustTier::Write,
                    std::collections::BTreeMap::from([(executable.clone(), digest)]),
                );
                Ok(())
            })
            .unwrap();
    }
    source
}

fn run(home: &Path, cwd: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", home.canonicalize().unwrap())
        .env("NOKO_STATE_DIR", home.join("state"))
        .current_dir(cwd.canonicalize().unwrap())
        .output()
        .unwrap()
}

#[cfg(target_os = "macos")]
#[test]
fn read_grant_reads_from_granted_working_directory() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let _source = fixture(home.path(), "#!/bin/sh\ncat data.txt\n");
    std::fs::write(project.path().join("data.txt"), "granted content\n").unwrap();
    let output = run(
        home.path(),
        project.path(),
        &["plugin", "exec", "reader", "--grant-cwd", "read"],
    );
    assert!(output.status.success(), "{output:?}");
    assert_eq!(output.stdout, b"granted content\n");
}

#[cfg(target_os = "macos")]
#[test]
fn read_grant_denies_writes_and_unrelated_reads_through_plugin_exec() {
    let home = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    let project = root.path().join("project");
    let outside = root.path().join("outside");
    std::fs::create_dir(&project).unwrap();
    std::fs::create_dir(&outside).unwrap();
    std::fs::write(project.join("data.txt"), "granted content\n").unwrap();
    std::fs::write(outside.join("secret.txt"), "private fixture\n").unwrap();
    let _source = fixture(
        home.path(),
        "#!/bin/sh\nset -e\n/bin/cat data.txt\nif printf forbidden > marker 2>/dev/null; then exit 11; fi\nif /bin/cat ../outside/secret.txt >/dev/null 2>&1; then exit 12; fi\n",
    );
    let output = run(
        home.path(),
        &project,
        &["plugin", "exec", "reader", "--grant-cwd", "read"],
    );
    assert!(output.status.success(), "{output:?}");
    assert_eq!(output.stdout, b"granted content\n");
    assert!(!project.join("marker").exists());
}

#[test]
fn write_grant_is_denied_without_manifest_declaration() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let _source = fixture(home.path(), "#!/bin/sh\nprintf unexpected > marker\n");
    let output = run(
        home.path(),
        project.path(),
        &["plugin", "exec", "reader", "--grant-cwd", "write"],
    );
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stderr)
            .contains("plugin hook grant does not permit the requested access"),
        "{output:?}"
    );
    assert!(!project.path().join("marker").exists());
}

#[cfg(target_os = "macos")]
#[test]
fn declared_write_grant_writes_into_working_directory() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let _source = fixture_with_command_options(
        home.path(),
        "#!/bin/sh\nprintf granted > result\n",
        "cwd_access='write'",
    );
    let output = run(
        home.path(),
        project.path(),
        &["plugin", "exec", "reader", "--grant-cwd", "write"],
    );
    assert!(output.status.success(), "{output:?}");
    assert_eq!(
        std::fs::read(project.path().join("result")).unwrap(),
        b"granted"
    );
}

#[test]
fn protected_working_directories_are_denied() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let _source = fixture(home.path(), "#!/bin/sh\nexit 0\n");
    std::fs::create_dir_all(project.path().join(".noko/plugins")).unwrap();
    for cwd in [home.path(), project.path()] {
        let output = run(
            home.path(),
            cwd,
            &["plugin", "exec", "reader", "--grant-cwd", "read"],
        );
        assert_eq!(output.status.code(), Some(1), "{output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("grant_denied: protected cwd"),
            "{output:?}"
        );
    }
}

#[test]
fn list_with_cwd_grant_is_usage_error() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let _source = fixture(home.path(), "#!/bin/sh\nexit 0\n");
    let output = run(
        home.path(),
        project.path(),
        &["plugin", "exec", "--list", "--grant-cwd", "read"],
    );
    assert_eq!(output.status.code(), Some(2), "{output:?}");
}

#[cfg(target_os = "macos")]
#[test]
fn sigint_terminates_child_process() {
    use std::process::Stdio;
    use std::time::{Duration, Instant};
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let _source = fixture(
        home.path(),
        "#!/bin/sh\necho $$ > \"$NOKO_PLUGIN_STATE_DIR/pid\"\nexec sleep 60\n",
    );
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "exec", "reader"])
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(project.path().canonicalize().unwrap())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let pid_file = home.path().join(".noko/plugins/state/fixture/pid");
    // Startup includes sandbox and plugin admission and can be delayed under test load.
    let deadline = Instant::now() + Duration::from_secs(90);
    while !pid_file.exists() && Instant::now() < deadline {
        if let Some(status) = child.try_wait().unwrap() {
            panic!("noko exited before child started: {status}");
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    if !pid_file.exists() {
        let _ = child.kill();
        let _ = child.wait();
        panic!("child did not create pid file");
    }
    let pid = std::fs::read_to_string(pid_file).unwrap().trim().to_owned();
    assert!(
        Command::new("kill")
            .args(["-INT", &child.id().to_string()])
            .status()
            .unwrap()
            .success()
    );
    let output = child.wait_with_output().unwrap();
    assert!(!output.status.success(), "{output:?}");
    let gone = Command::new("kill")
        .args(["-0", &pid])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .unwrap();
    assert!(!gone.success(), "child process {pid} survived SIGINT");
}

#[cfg(target_os = "macos")]
#[test]
fn stream_mode_delivers_more_than_eight_mib() {
    use std::io::Write;
    use std::process::Stdio;

    let home = tempfile::tempdir().unwrap();
    let source = tempfile::tempdir().unwrap();
    std::fs::create_dir(source.path().join("bin")).unwrap();
    let executable = source.path().join("bin/run");
    std::fs::write(&executable, "#!/bin/sh\nexec /usr/bin/wc -c\n").unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::write(source.path().join("noko-plugin.toml"), "id='stream-fixture'\nname='Fixture'\nversion='1.0.0'\n[[commands]]\nname='stream-reader'\nexecutable='bin/run'\nstdin='stream'\nflags=[]\n").unwrap();
    let linked = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "link"])
        .arg(source.path().canonicalize().unwrap())
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(home.path().canonicalize().unwrap())
        .output()
        .unwrap();
    assert!(linked.status.success(), "{linked:?}");
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "exec", "stream-reader"])
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(home.path().canonicalize().unwrap())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut stdin = child.stdin.take().unwrap();
    for _ in 0..(9 * 1024) {
        stdin.write_all(&[b'x'; 1024]).unwrap();
    }
    drop(stdin);
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success(), "{output:?}");
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "9437184");
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn help_flags_after_the_terminator_reach_the_plugin() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let _source = fixture(home.path(), "#!/bin/sh\nprintf '%s\\n' \"$@\"\n");
    for flag in ["--help", "-h"] {
        let output = run(
            home.path(),
            project.path(),
            &["plugin", "exec", "reader", "--", flag],
        );
        assert!(output.status.success(), "{output:?}");
        assert_eq!(
            output.stdout,
            format!("{flag}\n").into_bytes(),
            "{output:?}"
        );
    }
    let own = run(
        home.path(),
        project.path(),
        &["plugin", "exec", "reader", "--help"],
    );
    assert!(own.status.success(), "{own:?}");
    assert!(
        own.stdout.starts_with(b"Usage: noko plugin exec"),
        "{own:?}"
    );
}
