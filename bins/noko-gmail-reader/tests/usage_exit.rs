use std::process::Command;

#[test]
fn invalid_options_exit_with_usage_status() {
    let home = std::env::temp_dir().join(format!("noko-gmail-usage-{}", std::process::id()));
    std::fs::create_dir_all(&home).unwrap();
    for args in [
        vec!["--invalid-option"],
        vec![
            "graphql",
            "query",
            "{ profile { emailAddress } }",
            "--variables",
        ],
        vec![
            "graphql",
            "query",
            "{ profile { emailAddress } }",
            "--variables",
            "--help",
        ],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-gmail-reader"))
            .env_clear()
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(String::from_utf8_lossy(&output.stderr).contains("Invalid arguments"));
    }
    std::fs::remove_dir_all(home).unwrap();
}
