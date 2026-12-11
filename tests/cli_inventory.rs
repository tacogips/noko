use std::collections::BTreeSet;
use std::process::Command;

use noko::cli::{inventory::cli_inventory, toplevel::TopLevel};

#[test]
fn retained_top_level_commands_exact() {
    let home = tempfile::tempdir().expect("temporary home");
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .arg("--help")
        .env("HOME", home.path())
        .env("NOKO_STATE_DIR", home.path().join("state"))
        .output()
        .expect("run noko");
    assert!(output.status.success());
    assert!(output.stderr.is_empty());
    let help = String::from_utf8(output.stdout).expect("UTF-8 help");
    let listed: BTreeSet<_> = help
        .lines()
        .filter_map(|line| {
            let word = line.split_whitespace().next()?;
            TopLevel::from_word(word).map(TopLevel::name)
        })
        .collect();
    let expected: BTreeSet<_> = [
        "run",
        "workflow",
        "package",
        "node",
        "rrun",
        "session",
        "loop",
        "task",
        "specialist",
        "call-step",
        "workflow-call",
        "plugin",
        "serve",
        "graphql",
        "gql",
        "events",
        "routine",
        "hook",
        "instance",
        "environment",
        "model",
        "provider",
        "memory",
        "cache",
        "doctor",
        "storage",
        "gc",
        "setup",
        "voice",
        "auth",
        "sandbox",
        "version",
        "send",
        "research",
        "topic",
        "drone",
        "mesh",
        "board",
        "knowledge",
        "search",
        "tui",
    ]
    .into_iter()
    .collect();
    assert_eq!(expected.len(), 41);
    assert_eq!(listed, expected);
}

#[test]
fn every_catalog_cli_path_maps_to_toplevel() {
    for (path, _) in cli_inventory() {
        let mut words = path.split_whitespace();
        assert_eq!(words.next(), Some("noko"), "{path}");
        let word = words.next().expect("command in catalog path");
        assert!(TopLevel::from_word(word).is_some(), "{path}");
    }
}

#[test]
fn no_catalog_cli_path_is_superseded() {
    for (path, _) in cli_inventory() {
        for retired in [
            "noko ask",
            "noko remote",
            "noko bot",
            "noko worker",
            "noko serve pairing",
        ] {
            assert!(
                path != retired
                    && !path
                        .strip_prefix(retired)
                        .is_some_and(|suffix| suffix.starts_with(' ')),
                "{path}"
            );
        }
    }
}

#[test]
fn run_row_has_no_remote_options() {
    let inventory = cli_inventory();
    let (_, options) = inventory
        .iter()
        .find(|(path, _)| *path == "noko run")
        .expect("run row");
    for option in [
        "--remote",
        "--bot",
        "--endpoint",
        "--auth-token",
        "--auth-token-env",
    ] {
        assert!(!options.contains(&option), "{option}");
    }
}

#[test]
fn extension_commands_in_inventory() {
    for command in [
        "send",
        "research",
        "topic",
        "drone",
        "mesh",
        "board",
        "knowledge",
        "search",
    ] {
        assert_eq!(
            TopLevel::from_word(command).map(TopLevel::name),
            Some(command)
        );
        assert!(
            cli_inventory()
                .iter()
                .any(|(path, _)| path.split_whitespace().nth(1) == Some(command)),
            "{command}"
        );
    }
}
