#![forbid(unsafe_code)]

use std::process::Command;

#[test]
fn auth_commands_are_wired_without_opening_browser() {
    let home = tempfile::tempdir().unwrap();
    for action in ["status", "logout", "oauth2"] {
        let mut command = Command::new(env!("CARGO_BIN_EXE_noko-wrike-reader"));
        command
            .env_clear()
            .env("HOME", home.path())
            .args(["auth", action]);
        if action != "oauth2" {
            command.env("WRIKE_GATEWAY_API_CLIENT_ID", "synthetic-client");
        }
        let output = command.output().unwrap();
        if action == "oauth2" {
            assert!(!output.status.success());
        } else {
            assert!(output.status.success());
        }
        let combined = format!(
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(!combined.contains("not yet available"));
    }
}
