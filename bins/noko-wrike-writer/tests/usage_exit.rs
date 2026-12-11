use std::process::Command;

#[test]
fn graphql_rejects_invalid_options_with_usage_status() {
    let home = tempfile::tempdir().unwrap();
    for (args, diagnostic) in [
        (
            vec!["graphql", "search", "task", "--unknown"],
            "Unknown option",
        ),
        (
            vec!["graphql", "search", "task", "--limit"],
            "Missing value for --limit",
        ),
        (
            vec!["graphql", "search", "task", "--limit", "--other"],
            "Missing value for --limit",
        ),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-wrike-writer"))
            .env_clear()
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(diagnostic),
            "{args:?}: {output:?}"
        );
    }
    let output = Command::new(env!("CARGO_BIN_EXE_noko-wrike-writer"))
        .env_clear()
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(["graphql", "schema"])
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(0),
        "positive control: {output:?}"
    );
}
