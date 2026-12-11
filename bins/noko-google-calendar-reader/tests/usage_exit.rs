use std::process::Command;

#[test]
fn invalid_command_exits_with_usage_status() {
    let home =
        std::env::temp_dir().join(format!("noko-calendar-reader-usage-{}", std::process::id()));
    std::fs::create_dir_all(&home).unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko-google-calendar-reader"))
        .env_clear()
        .env("HOME", &home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .arg("--invalid-option")
        .output()
        .unwrap();
    std::fs::remove_dir_all(home).unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&output.stderr).contains("Invalid command"));
}
