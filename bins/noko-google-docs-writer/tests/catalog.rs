use noko_plugin_gdocs_core::{DocProduct, DocRole, catalog};
use std::process::Command;

#[test]
fn drive_resumable_upload_command_is_not_exposed_by_docs_writer() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["files", "upload", "--dry-run"])
        .output()
        .expect("run writer");
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stdout).contains("FORBIDDEN_COMMAND"));
}

#[test]
fn writer_rejects_base_url_override() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args([
            "document",
            "create",
            "--title",
            "synthetic",
            "--base-url",
            "http://localhost",
        ])
        .output()
        .expect("run writer");
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stdout).contains("INVALID_ARGUMENT"));
}

#[test]
fn catalog_writer_commands_are_accepted_for_dry_run() {
    let home = tempfile::tempdir().expect("temporary home");
    for command in catalog::commands(DocProduct::Docs, DocRole::Writer) {
        let mut process = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-writer"));
        process
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(command.split_whitespace())
            .arg("--dry-run");
        match *command {
            "document create" => {
                process.args(["--title", "synthetic"]);
            }
            "document batch-update" => {
                process.args(["--document-id", "synthetic", "--text", "hello"]);
            }
            _ => panic!("unhandled command: {command}"),
        }
        let output = process.output().expect("run writer");
        assert!(output.status.success(), "{command}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stdout).contains("dryRun"),
            "{command}"
        );
    }
}

#[test]
fn dry_run_rejects_missing_required_flags() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["document", "create", "--dry-run"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
}

#[test]
fn catalog_reader_commands_are_denied() {
    let home = tempfile::tempdir().expect("temporary home");
    for command in catalog::commands(DocProduct::Docs, DocRole::Reader) {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-writer"))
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
    let command = catalog::commands(DocProduct::Docs, DocRole::Writer)[0];
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-writer"))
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
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-docs-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["document", "create", "--title", "fixture"])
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
