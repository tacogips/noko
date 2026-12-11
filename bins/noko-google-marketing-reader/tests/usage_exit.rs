use std::process::Command;

#[test]
fn invalid_options_exit_with_usage_status() {
    let home = std::env::temp_dir().join(format!("noko-marketing-usage-{}", std::process::id()));
    std::fs::create_dir_all(&home).unwrap();
    for args in [
        vec!["--invalid-option"],
        vec!["auth", "login", "--product"],
        vec!["auth", "login", "--product", "--invalid-option"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-marketing-reader"))
            .env_clear()
            .env("HOME", &home)
            .env("NOKO_STATE_DIR", home.join("state"))
            .args(&args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
    }
    std::fs::remove_dir_all(home).unwrap();
}
