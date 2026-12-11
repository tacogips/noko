use std::process::Command;

#[test]
fn request_options_reject_invalid_arguments_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    let prefix = [
        "reader",
        "projects.locations.processors.list",
        "--param",
        "parent=projects/fixture/locations/us",
    ];
    for invalid in [
        vec!["--unknown", "value"],
        vec!["--location"],
        vec!["--location", "--other"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-document-ocr-deleter"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(prefix)
            .args(&invalid)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{invalid:?}: {output:?}");
        assert!(String::from_utf8_lossy(&output.stderr).contains("invalid_argument"));
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-document-ocr-deleter"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(prefix)
        .args(["--location", "us"])
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(4),
        "positive control: {output:?}"
    );
    assert!(String::from_utf8_lossy(&output.stderr).contains("AUTH_REQUIRED"));
}
