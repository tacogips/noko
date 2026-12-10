use std::process::Command;

#[test]
fn graphql_options_reject_invalid_arguments_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for args in [
        vec![
            "graphql",
            "query",
            r#"{ searchPosts(query: "invented") { pageInfo { nextToken } } }"#,
            "--unknown",
        ],
        vec![
            "graphql",
            "query",
            r#"{ searchPosts(query: "invented") { pageInfo { nextToken } } }"#,
            "--timeout-ms",
        ],
        vec![
            "graphql",
            "query",
            r#"{ searchPosts(query: "invented") { pageInfo { nextToken } } }"#,
            "--timeout-ms",
            "--other",
        ],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-x-reader"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("VALIDATION_ERROR"),
            "{args:?}: {output:?}"
        );
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-x-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["graphql", "query", "--help"])
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(0),
        "positive control: {output:?}"
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("Usage:"));
    let output = Command::new(env!("CARGO_BIN_EXE_noko-x-reader"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args([
            "graphql",
            "query",
            r#"{ searchPosts(query: "invented") { pageInfo { nextToken } } }"#,
            "--timeout-ms",
            "100",
        ])
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(3),
        "valid-option control: {output:?}"
    );
    assert!(String::from_utf8_lossy(&output.stderr).contains("AUTH_MISSING"));
}
