use noko_plugin_gdocs_core::{DocProduct, DocRole, catalog};
use std::process::Command;

#[test]
fn catalog_commands_are_accepted_for_dry_run() {
    let home = tempfile::tempdir().expect("temporary home");
    let input = home.path().canonicalize().unwrap().join("input.json");
    std::fs::write(&input, b"{}").expect("fixture input");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&input, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    for command in catalog::commands(DocProduct::Sheets, DocRole::Reader) {
        let mut process = Command::new(env!("CARGO_BIN_EXE_noko-google-sheet-reader"));
        process
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(command.split_whitespace())
            .arg("--dry-run");
        for (flag, value) in [
            ("page-token", "fixture"),
            ("drive-id", "fixture"),
            ("file-id", "fixture"),
            ("permission-id", "fixture"),
            ("comment-id", "fixture"),
            ("reply-id", "fixture"),
            ("revision-id", "fixture"),
            ("mime-type", "text/plain"),
            ("spreadsheet-id", "fixture"),
            ("range", "A1"),
            ("metadata-id", "1"),
        ] {
            if catalog::flags(command).contains(&flag) {
                process.arg(format!("--{flag}")).arg(value);
            }
        }
        if catalog::flags(command).contains(&"input-file") {
            process.arg("--input-file").arg(&input);
        }
        let output = process.output().expect("run reader");
        assert!(output.status.success(), "{command}: {:?}", output);
        assert!(
            String::from_utf8_lossy(&output.stdout).contains("dryRun"),
            "{command}"
        );
    }
}

#[test]
fn catalog_writer_commands_are_denied() {
    for command in catalog::commands(DocProduct::Sheets, DocRole::Writer) {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-sheet-reader"))
            .env_clear()
            .args(command.split_whitespace())
            .arg("--dry-run")
            .output()
            .expect("run reader");
        assert_eq!(output.status.code(), Some(2), "{command}");
        assert!(
            String::from_utf8_lossy(&output.stdout).contains("FORBIDDEN_COMMAND"),
            "{command}"
        );
    }
}

#[test]
fn missing_credentials_require_authentication() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-sheet-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("XDG_STATE_HOME", home.path().join("state"))
        .args(["spreadsheet", "get"])
        .output()
        .expect("run reader");
    assert_eq!(output.status.code(), Some(4), "{output:?}");
    assert!(String::from_utf8_lossy(&output.stdout).contains("AUTH_REQUIRED"));
}

#[test]
fn unsupported_base_url_is_rejected_without_dispatch() {
    let home = tempfile::tempdir().expect("temporary home");
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("listener");
    listener
        .set_nonblocking(true)
        .expect("nonblocking listener");
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-sheet-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["spreadsheet", "get", "--spreadsheet-id", "fixture"])
        .args(["--base-url", &origin])
        .output()
        .expect("execute Google binary");
    assert_eq!(output.status.code(), Some(2), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stdout).contains("INVALID_ARGUMENT"),
        "{output:?}"
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("--base-url"));
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
}

#[cfg(feature = "loopback-test")]
#[test]
fn unsafe_loopback_origin_is_rejected_before_dispatch() {
    let home = tempfile::tempdir().unwrap();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let port = listener.local_addr().unwrap().port();
    for origin in [
        format!("http://example.invalid:{port}"),
        format!("http://user@127.0.0.1:{port}"),
        format!("http://127.0.0.1:{port}?q=1"),
        format!("http://127.0.0.1:{port}#fragment"),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-sheet-reader"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env("NOKO_GDOCS_TEST_LOOPBACK", &origin)
            .args(["spreadsheet", "get", "--spreadsheet-id", "fixture"])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{origin}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stdout)
                .contains("VALIDATION_ERROR: invalid Google Documents loopback URL"),
            "{origin}: {output:?}"
        );
        assert_eq!(
            listener.accept().unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
    }
}
