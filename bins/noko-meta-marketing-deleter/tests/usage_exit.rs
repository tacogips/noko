use std::process::Command;

#[test]
fn invalid_options_exit_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for args in [
        vec![
            "graph",
            "delete",
            "--api-version",
            "v25.0",
            "--path",
            "123",
            "--confirm-path",
            "123",
            "--unknown",
            "value",
        ],
        vec![
            "graph",
            "delete",
            "--path",
            "123",
            "--confirm-path",
            "123",
            "--api-version",
        ],
        vec![
            "graph",
            "delete",
            "--path",
            "123",
            "--confirm-path",
            "123",
            "--api-version",
            "--other",
        ],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-meta-marketing-deleter"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        let combined = [output.stdout, output.stderr].concat();
        assert!(
            String::from_utf8_lossy(&combined).contains("invalid arguments"),
            "{args:?}"
        );
    }
}
