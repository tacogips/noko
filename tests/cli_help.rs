use std::process::{Command, Output};

use noko::cli::toplevel::TopLevel;

fn run(args: &[&str]) -> Output {
    let home = tempfile::tempdir().unwrap();
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .args(args)
        .output()
        .expect("run noko")
}

#[test]
fn help_stdout_exit_zero_for_every_command() {
    for command in TopLevel::ALL {
        let output = run(&[command.name(), "--help"]);
        assert!(output.status.success(), "{}", command.name());
        assert!(!output.stdout.is_empty(), "{}", command.name());
        assert!(output.stderr.is_empty(), "{}", command.name());
    }
}

#[test]
fn global_help_omits_hidden_and_superseded() {
    let output = run(&["--help"]);
    let help = String::from_utf8(output.stdout).expect("UTF-8 help");
    for word in ["__noko-", "ask", "remote", "bot", "worker", "pairing"] {
        assert!(
            help.split(|c: char| !c.is_ascii_alphanumeric() && c != '-' && c != '_')
                .all(|part| part != word),
            "{word}"
        );
    }
}

#[test]
fn help_has_no_prohibited_terms() {
    let mut outputs = vec![run(&["--help"])];
    outputs.extend(
        TopLevel::ALL
            .into_iter()
            .map(|command| run(&[command.name(), "--help"])),
    );
    for output in outputs {
        let help = String::from_utf8(output.stdout)
            .expect("UTF-8 help")
            .to_ascii_lowercase();
        for term in ["gateway", "riela", "addon"] {
            assert!(!help.contains(term), "{term}");
        }
    }
}

#[test]
fn version_prints_and_exits_zero() {
    let output = run(&["version"]);
    assert!(output.status.success());
    assert!(!output.stdout.is_empty());
    assert!(output.stderr.is_empty());
}

#[test]
fn version_flags_match_version_command_and_reject_extra_arguments() {
    let expected = run(&["version"]);
    for flag in ["--version", "-V"] {
        let output = run(&[flag]);
        assert!(output.status.success());
        assert_eq!(output.stdout, expected.stdout);
        assert!(output.stderr.is_empty());
        assert_eq!(run(&[flag, "extra"]).status.code(), Some(2));
    }
}
