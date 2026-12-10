use noko_plugin_gdocs_core::{DocProduct, DocRole, catalog};
use std::process::Command;

#[test]
fn catalog_writer_commands_are_accepted_for_dry_run() {
    let home = tempfile::tempdir().expect("temporary home");
    for command in catalog::commands(DocProduct::Sheets, DocRole::Writer) {
        let input = home.path().canonicalize().unwrap().join("input.json");
        std::fs::write(&input, b"{\"requests\":[]}").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&input, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        let mut args = Vec::new();
        for (flag, value) in [
            ("title", "title"),
            ("name", "name"),
            ("parent-id", "parent"),
            ("file-id", "id"),
            ("confirm-file-id", "id"),
            ("add-parents", "parent"),
            ("permission-id", "id"),
            ("confirm-permission-id", "id"),
            ("type", "user"),
            ("role", "writer"),
            ("comment-id", "id"),
            ("confirm-comment-id", "id"),
            ("reply-id", "id"),
            ("confirm-reply-id", "id"),
            ("revision-id", "id"),
            ("confirm-revision-id", "id"),
            ("content", "text"),
            ("spreadsheet-id", "id"),
            ("confirm-spreadsheet-id", "id"),
            ("sheet-id", "1"),
            ("destination-spreadsheet-id", "id"),
            ("range", "A1"),
            ("confirm-range", "A1"),
            ("mime-type", "text/plain"),
        ] {
            if catalog::flags(command).contains(&flag) {
                args.extend([format!("--{flag}"), value.to_owned()]);
            }
        }
        for flag in [
            "acknowledge-permanent-delete",
            "keep-forever",
            "confirm-clear",
        ] {
            if catalog::flags(command).contains(&flag) {
                args.push(format!("--{flag}"));
            }
        }
        if catalog::flags(command).contains(&"input-file") {
            args.extend(["--input-file".into(), input.to_string_lossy().into_owned()]);
        }
        if catalog::flags(command).contains(&"input") {
            args.extend(["--input".into(), input.to_string_lossy().into_owned()]);
        }
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-sheet-writer"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(command.split_whitespace())
            .args(args)
            .arg("--dry-run")
            .output()
            .expect("run writer");
        if *command == "files replace-content" {
            assert!(!output.status.success(), "{command}");
            assert!(String::from_utf8_lossy(&output.stdout).contains("COMMAND_UNAVAILABLE"));
            continue;
        }
        assert!(output.status.success(), "{command}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stdout).contains("dryRun"),
            "{command}"
        );
    }
}

#[test]
fn catalog_reader_commands_are_denied() {
    let home = tempfile::tempdir().expect("temporary home");
    for command in catalog::commands(DocProduct::Sheets, DocRole::Reader) {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-sheet-writer"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(command.split_whitespace())
            .arg("--dry-run")
            .output()
            .expect("run writer");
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
    let command = catalog::commands(DocProduct::Sheets, DocRole::Writer)[0];
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-sheet-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("XDG_STATE_HOME", home.path().join("state"))
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(command.split_whitespace())
        .output()
        .expect("run writer");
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
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-sheet-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["spreadsheet", "create", "--title", "fixture"])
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
