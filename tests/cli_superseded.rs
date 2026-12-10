use std::process::{Command, Output};

use noko::cli::toplevel::TopLevel;

fn run(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .output()
        .expect("run noko")
}

fn rejected(args: &[&str], expected: &str) {
    let output = run(args);
    assert_eq!(output.status.code(), Some(2), "{args:?}");
    assert!(output.stdout.is_empty(), "{args:?}");
    let stderr = String::from_utf8(output.stderr).expect("UTF-8 stderr");
    assert!(stderr.contains(expected), "{args:?}: {stderr}");
    assert!(!stderr.to_ascii_lowercase().contains("gateway"), "{args:?}");
}

#[test]
fn superseded_ask_rejected() {
    rejected(&["ask"], "ask");
}
#[test]
fn superseded_ask_tool_server_rejected() {
    rejected(&["ask", "tool-server"], "ask");
}
#[test]
fn superseded_remote_rejected() {
    rejected(&["remote"], "remote");
}
#[test]
fn superseded_bot_rejected() {
    rejected(&["bot"], "bot");
}
#[test]
fn superseded_worker_rejected() {
    rejected(&["worker"], "worker");
}
#[test]
fn superseded_serve_pairing_rejected() {
    rejected(&["serve", "pairing"], "pairing");
}

#[test]
fn remote_flag_rejected_on_every_command() {
    for command in TopLevel::ALL {
        for flag in ["--remote", "--remote=value"] {
            rejected(&[command.name(), "subcommand", flag], "remote");
        }
    }
}

#[test]
fn bot_flag_rejected_on_every_command() {
    for command in TopLevel::ALL {
        for flag in ["--bot", "--bot=value"] {
            rejected(&[command.name(), "subcommand", flag], "bot");
        }
    }
}

#[test]
fn endpoint_is_supported_for_run_and_rejected_for_loop_start() {
    let help = run(&["run", "--help"]);
    assert!(help.status.success());
    let text = String::from_utf8(help.stdout).unwrap();
    for flag in ["--endpoint", "--auth-token", "--auth-token-env"] {
        assert!(text.contains(flag), "{flag}: {text}");
    }
    for flag in ["--endpoint", "--endpoint=http://127.0.0.1:1"] {
        let args = if flag.contains('=') {
            vec!["loop", "start", "workflow", flag]
        } else {
            vec!["loop", "start", "workflow", flag, "http://127.0.0.1:1"]
        };
        rejected(&args, "--endpoint");
    }
}

#[test]
fn orchestration_commands_known() {
    for command in [
        "send",
        "research",
        "topic",
        "drone",
        "mesh",
        "search",
        "knowledge",
        "board",
    ] {
        let output = run(&[command, "--help"]);
        assert!(output.status.success(), "{command}");
        assert!(!output.stdout.is_empty(), "{command}");
        assert!(output.stderr.is_empty(), "{command}");
    }
}

#[test]
fn send_bot_flag_still_superseded() {
    rejected(&["send", "--bot", "research", "x"], "bot");
}

#[test]
fn task_is_work_runtime_not_board() {
    let output = run(&["task", "--help"]);
    assert!(output.status.success());
    let help = String::from_utf8(output.stdout).unwrap();
    assert!(
        help.contains("handover") && help.contains("reconcile"),
        "{help}"
    );
    assert!(!help.contains("board"), "{help}");
}

#[test]
fn unknown_hidden_modes_rejected() {
    for command in ["__noko-addon-worker", "__noko-phone-audio", "__noko-other"] {
        rejected(&[command], "unknown command");
    }
}

#[test]
fn hidden_mode_with_extra_args_is_usage() {
    for command in ["__noko-private-workflow-worker", "__noko-node-worker"] {
        let output = run(&[command, "extra"]);
        assert_eq!(output.status.code(), Some(2));
        assert!(output.stdout.is_empty());
        assert!(
            !String::from_utf8_lossy(&output.stderr)
                .to_ascii_lowercase()
                .contains("gateway")
        );
    }
}

#[test]
fn flags_after_separator_are_not_rejected() {
    for flag in ["--remote", "--bot"] {
        let output = run(&["plugin", "exec", "--offline", "unknown-command", "--", flag]);
        assert_eq!(output.status.code(), Some(2));
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("plugin command not found"),
            "{flag}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}
