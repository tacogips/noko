use std::process::Command;

#[test]
fn help_and_version_have_no_gateway_wording() {
    for flag in ["--help", "--version"] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko-google-analytics-writer"))
            .arg(flag)
            .env_clear()
            .output()
            .expect("writer binary should start");
        assert!(output.status.success(), "{flag} failed");
        let stdout = String::from_utf8_lossy(&output.stdout).to_lowercase();
        let stderr = String::from_utf8_lossy(&output.stderr).to_lowercase();
        assert!(!stdout.contains("gateway"), "unexpected wording in stdout");
        assert!(!stderr.contains("gateway"), "unexpected wording in stderr");
    }
}
