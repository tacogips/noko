use std::process::Command;

#[test]
fn invalid_options_exit_with_usage_status() {
    let home = std::env::temp_dir().join(format!("noko-analytics-usage-{}", std::process::id()));
    std::fs::create_dir_all(&home).unwrap();
    for args in [
        vec!["--invalid-option"],
        vec!["graphql", "query", "{ __typename }", "--variables"],
        vec![
            "graphql",
            "query",
            "{ __typename }",
            "--variables",
            "--help",
        ],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-analytics-reader"))
            .env_clear()
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(!output.stderr.is_empty());
    }
    std::fs::remove_dir_all(home).unwrap();
}
