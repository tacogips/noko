use std::process::Command;

fn command(args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_noko-ai-agents"))
        .env_clear()
        .args(args)
        .output()
        .expect("run binary")
}

#[test]
fn help_and_version_are_clean() {
    for arg in ["--help", "--version"] {
        let output = command(&[arg]);
        assert!(output.status.success());
        let text = String::from_utf8(output.stdout).expect("UTF-8 output");
        assert!(!text.to_lowercase().contains("gateway"));
        assert!(!text.is_empty());
        if arg == "--version" {
            assert!(text.contains(include_str!("../../../VERSION").trim()));
            assert!(text.contains("noko-ai-agents"));
            assert!(text.contains("rust"));
        }
    }
}

#[test]
fn external_agent_conflicts_with_permissions_in_either_order() {
    for args in [
        ["client", "--permissions", "ask", "--agent", "/nonexistent"],
        ["client", "--agent", "/nonexistent", "--permissions", "ask"],
    ] {
        let output = command(&args);
        assert_eq!(output.status.code(), Some(2));
        assert!(
            String::from_utf8_lossy(&output.stderr)
                .contains("UsageError: --permissions cannot be combined with --agent")
        );
    }
}

#[test]
fn readiness_uses_explicit_environment() {
    let binary = env!("CARGO_BIN_EXE_noko-ai-agents");
    let missing = command(&["readiness", "--vendor", "openai"]);
    assert_eq!(missing.status.code(), Some(1));
    let present = Command::new(binary)
        .env_clear()
        .env("OPENAI_API_KEY", "test-key")
        .args(["readiness", "--vendor", "openai"])
        .output()
        .expect("run binary");
    assert!(present.status.success());
}
