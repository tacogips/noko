use std::process::Command;

#[test]
fn missing_and_unknown_registry_actions_are_usage_errors() {
    for args in [
        &["package", "registry"][..],
        &["package", "registry", "unknown"][..],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .output()
            .expect("run noko");
        assert_eq!(output.status.code(), Some(2), "{output:?}");
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            stderr.contains("Usage: noko package registry <add|list|remove|index>"),
            "{stderr}"
        );
    }
}
