#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use std::{collections::BTreeSet, process::Output};

fn run(env: &IsolatedNokoEnv, args: &[&str], origin: bool) -> Output {
    let mut command = env.command();
    command.args(args);
    if origin {
        command.env("NOKO_WEB_ORIGIN", "http://localhost:8787");
    } else {
        command.env_remove("NOKO_WEB_ORIGIN");
    }
    command.output().unwrap()
}

#[test]
fn auth_paths_match_catalog() {
    let home = IsolatedNokoEnv::new();
    let entries: Vec<_> = noko::cli::inventory::cli_inventory()
        .into_iter()
        .filter(|(path, _)| path.starts_with("noko auth "))
        .collect();
    let paths: BTreeSet<_> = entries.iter().map(|(path, _)| *path).collect();
    assert_eq!(
        paths,
        [
            "noko auth invite",
            "noko auth users",
            "noko auth revoke-user",
            "noko auth revoke-key"
        ]
        .into_iter()
        .collect()
    );
    for (path, options) in entries {
        let mut args: Vec<_> = path.split_whitespace().skip(1).collect();
        args.push("--help");
        let output = run(&home, &args, false);
        assert!(output.status.success());
        let help = String::from_utf8(output.stdout).unwrap();
        for option in options {
            assert!(help.contains(option));
        }
    }
}
#[test]
fn auth_invite_requires_web_origin_exit_2() {
    let home = IsolatedNokoEnv::new();
    assert_eq!(
        run(&home, &["auth", "invite", "alice"], false)
            .status
            .code(),
        Some(2)
    );
}
#[test]
fn auth_invite_prints_token_only_on_stdout() {
    let home = IsolatedNokoEnv::new();
    let output = run(&home, &["auth", "invite", "alice"], true);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout = String::from_utf8(output.stdout).unwrap();
    let token = stdout
        .lines()
        .next()
        .unwrap()
        .split("#invitation=")
        .nth(1)
        .unwrap();
    assert!(!token.is_empty());
    assert_eq!(stdout.matches(token).count(), 1);
    assert!(!String::from_utf8_lossy(&output.stderr).contains(token));
    assert!(stdout.contains("Expires:"));
}
#[test]
fn auth_users_lists_invited_user() {
    let home = IsolatedNokoEnv::new();
    assert!(
        run(&home, &["auth", "invite", "alice"], true)
            .status
            .success()
    );
    for args in [
        &["auth", "users"][..],
        &["auth", "users", "--output", "json"][..],
    ] {
        let output = run(&home, args, true);
        assert!(output.status.success());
        assert!(String::from_utf8_lossy(&output.stdout).contains("alice"));
    }
}
#[test]
fn auth_revoke_user_and_unknown_user_exit_1() {
    let home = IsolatedNokoEnv::new();
    assert!(
        run(&home, &["auth", "invite", "alice"], true)
            .status
            .success()
    );
    assert!(
        run(&home, &["auth", "revoke-user", "alice"], true)
            .status
            .success()
    );
    let users = run(&home, &["auth", "users", "--output", "json"], true);
    assert!(users.status.success());
    let users: serde_json::Value = serde_json::from_slice(&users.stdout).unwrap();
    assert_eq!(users["users"][0]["name"], "alice");
    assert_eq!(users["users"][0]["enabled"], false);
    assert_eq!(
        run(&home, &["auth", "revoke-user", "missing"], true)
            .status
            .code(),
        Some(1)
    );
}
#[test]
fn auth_revoke_key_unknown_exit_1() {
    let home = IsolatedNokoEnv::new();
    assert_eq!(
        run(&home, &["auth", "revoke-key", "missing"], true)
            .status
            .code(),
        Some(1)
    );
}

#[test]
fn auth_ignores_legacy_web_auth_root() {
    let env = IsolatedNokoEnv::new();
    let ignored = env.root().join("ignored-web-auth");
    let output = env
        .command()
        .env("NOKO_WEB_AUTH_ROOT", &ignored)
        .env("NOKO_WEB_ORIGIN", "http://localhost:8787")
        .args(["auth", "invite", "alice"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(!ignored.exists());
}
