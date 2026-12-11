use std::{path::PathBuf, process::Command};

struct Home(PathBuf);
impl Home {
    fn new() -> Self {
        let path = std::env::temp_dir().join(format!(
            "noko-usage-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&path).unwrap();
        Self(path)
    }
}
impl Drop for Home {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[test]
fn usage_errors_exit_two() {
    let home = Home::new();
    let run = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_noko-thread-reader"))
            .env_clear()
            .env("HOME", &home.0)
            .env("NOKO_STATE_DIR", home.0.join("state"))
            .args(args)
            .output()
            .unwrap()
    };
    for (args, diagnostic) in [
        (&["invalid-command"][..], "unknown reader command"),
        (
            &["intent-follow", "--username"][..],
            "invalid Threads input",
        ),
        (
            &["intent-follow", "--username", "--other"][..],
            "invalid Threads input",
        ),
    ] {
        let output = run(args);
        let text = format!(
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(output.status.code(), Some(2), "{args:?}: {text}");
        assert!(text.contains(diagnostic), "{args:?}: {text}");
    }
    assert!(run(&["--help"]).status.success());
}
