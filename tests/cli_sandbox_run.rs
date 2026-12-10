#![cfg(unix)]
use std::{
    path::Path,
    process::{Command, Output},
};

fn fixture_dir() -> tempfile::TempDir {
    tempfile::tempdir().unwrap()
}

fn run(home: &Path, work: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .env_clear()
        .env("HOME", home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .env("PATH", "/usr/bin:/bin")
        .env("SANDBOX_TEST_ALLOWED", "present")
        .env("SANDBOX_TEST_HIDDEN", "secret")
        .current_dir(work)
        .args(["sandbox", "run"])
        .args(args)
        .output()
        .unwrap()
}

#[test]
fn unavailable_backend_never_executes_command() {
    let home = fixture_dir();
    let work = fixture_dir();
    let home = home.path().canonicalize().unwrap();
    let work = work.path().canonicalize().unwrap();
    let backend = if cfg!(target_os = "macos") {
        "bubblewrap"
    } else {
        "seatbelt"
    };
    let result = run(
        &home,
        &work,
        &["--backend", backend, "--", "/bin/echo", "must-not-run"],
    );
    assert_eq!(result.status.code(), Some(125));
    assert!(result.stdout.is_empty());
    let expected = if cfg!(target_os = "macos") {
        "Bubblewrap requires Linux"
    } else {
        "Seatbelt requires macOS"
    };
    assert!(String::from_utf8_lossy(&result.stderr).contains(expected));
}

#[cfg(target_os = "macos")]
#[test]
fn seatbelt_enforces_explicit_path_and_network_grants() {
    let home = fixture_dir();
    let work = fixture_dir();
    let home = home.path().canonicalize().unwrap();
    let work = work.path().canonicalize().unwrap();
    let writable = work.join("writable");
    let readable = work.join("readable");
    let credential = work.join("credential");
    for path in [&writable, &readable, &credential] {
        std::fs::create_dir(path).unwrap();
    }
    for (flag, path, permitted) in [
        ("--write-path", &writable, true),
        ("--read-path", &readable, false),
        ("--credential-path", &credential, false),
    ] {
        let output = path.join("output");
        let result = run(
            &home,
            &work,
            &[
                flag,
                path.to_str().unwrap(),
                "--",
                "/bin/sh",
                "-c",
                "echo test > \"$1\"",
                "sh",
                output.to_str().unwrap(),
            ],
        );
        assert_eq!(
            result.status.success(),
            permitted,
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        assert_eq!(output.exists(), permitted);
        if !permitted {
            assert!(
                !matches!(result.status.code(), None | Some(2 | 125)),
                "unexpected exit status: {:?}",
                result.status.code()
            );
            assert!(
                String::from_utf8_lossy(&result.stderr).contains("Operation not permitted"),
                "{}",
                String::from_utf8_lossy(&result.stderr)
            );
        }
    }
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port().to_string();
    let denied = run(
        &home,
        &work,
        &["--", "/usr/bin/nc", "-z", "-w", "2", "127.0.0.1", &port],
    );
    assert!(!denied.status.success());
    assert!(!matches!(denied.status.code(), None | Some(2 | 125)));
    let result = run(
        &home,
        &work,
        &[
            "--allow-network",
            "--",
            "/usr/bin/nc",
            "-z",
            "-w",
            "2",
            "127.0.0.1",
            &port,
        ],
    );
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
}

#[cfg(target_os = "macos")]
#[test]
fn seatbelt_streams_output_limits_writes_and_environment() {
    let home = fixture_dir();
    let work = fixture_dir();
    let home = home.path().canonicalize().unwrap();
    let work = work.path().canonicalize().unwrap();
    let result = run(
        &home,
        &work,
        &[
            "--backend",
            "seatbelt",
            "--env",
            "SANDBOX_TEST_ALLOWED",
            "--",
            "/bin/sh",
            "-c",
            "printf '%s:%s' \"$SANDBOX_TEST_ALLOWED\" \"${SANDBOX_TEST_HIDDEN-unset}\"; echo bad > denied",
        ],
    );
    assert!(!result.status.success());
    assert_eq!(result.stdout, b"present:unset");
    assert!(!work.join("denied").exists());
    let result = run(
        &home,
        &work,
        &["--backend", "seatbelt", "--", "/bin/echo", "hello"],
    );
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert_eq!(result.stdout, b"hello\n");
}

#[cfg(target_os = "macos")]
#[test]
fn seatbelt_enforces_timeout_and_child_exit() {
    let home = fixture_dir();
    let work = fixture_dir();
    let home = home.path().canonicalize().unwrap();
    let work = work.path().canonicalize().unwrap();
    let started = std::time::Instant::now();
    let result = run(
        &home,
        &work,
        &[
            "--timeout-ms",
            "3000",
            "--",
            "/bin/sh",
            "-c",
            "printf started; exec /bin/sleep 30",
        ],
    );
    assert!(!result.status.success());
    assert_eq!(result.stdout, b"started");
    assert!(started.elapsed() < std::time::Duration::from_secs(20));
    let result = run(&home, &work, &["--", "/bin/sh", "-c", "exit 17"]);
    assert_eq!(result.status.code(), Some(17));
}

#[test]
fn env_help_and_assignment_validation() {
    let home = fixture_dir();
    let work = fixture_dir();
    let help = run(home.path(), work.path(), &["--help"]);
    assert!(help.status.success());
    let text = String::from_utf8(help.stdout).unwrap();
    assert!(text.contains("[--env NAME]..."));
    assert!(!text.contains("NAME=VALUE"));
    let invalid = run(
        home.path(),
        work.path(),
        &["--env", "FOO=bar", "--", "/bin/true"],
    );
    assert_eq!(invalid.status.code(), Some(2));
}
