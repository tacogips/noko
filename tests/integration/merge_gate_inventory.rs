use std::process::Command;

#[test]
fn extension_commands_dispatch() {
    for (command, status, message) in [
        ("send", 2, "Usage: noko send"),
        ("research", 2, "missing research argument"),
        ("topic", 2, "missing topic command"),
        ("drone", 2, "Usage:"),
        ("mesh", 2, "Usage: noko mesh"),
        ("board", 2, "expected board subcommand"),
        ("knowledge", 2, "expected knowledge subcommand"),
        ("search", 2, "missing search query"),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .arg(command)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(status), "{command}");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains(message),
            "{command}"
        );
    }
}
