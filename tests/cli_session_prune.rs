//! `session prune` removes artifact directories only for the store that owns them.
#![cfg(unix)]
#![forbid(unsafe_code)]
mod cli_gc_support;
mod common;
use cli_gc_support::{artifact, mark, sessions, skipped, store};
use common::config_db::IsolatedNokoEnv;
use noko_session::SessionStatus::{Completed, Running};

const FOREIGN: &str = "artifactOwnedByAnotherStore";

fn configured_store(env: &IsolatedNokoEnv) -> std::path::PathBuf {
    let dir = env.root().join("sessions");
    cli_gc_support::private_dir(&dir);
    let database = dir.join("runtime-message-log.sqlite");
    let config = env.default_config_toml().replace(
        &format!(
            "database = {:?}",
            env.database_path().to_string_lossy().as_ref()
        ),
        &format!("database = {:?}", database.to_string_lossy().as_ref()),
    );
    env.set_config(&config);
    dir
}

fn ok(env: &IsolatedNokoEnv, args: &[&str]) -> serde_json::Value {
    let output = env.command().args(args).output().unwrap();
    assert!(
        output.status.success(),
        "{args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn configured_store_prune_keeps_artifacts_owned_by_another_store() {
    let env = IsolatedNokoEnv::new();
    let configured = configured_store(&env);
    let other = env.root().join("elsewhere");
    store(&configured, &[("shared", Completed)]);
    store(&other, &[("shared", Running)]);
    let owned = artifact(env.artifact_root(), "shared");
    mark(&owned, "shared", &other);
    let preview = ok(&env, &["session", "prune", "--dry-run"]);
    let applied = ok(&env, &["session", "prune"]);
    assert_eq!(std::fs::read(&owned).unwrap(), b"keep", "{applied}");
    for value in [&preview, &applied] {
        assert_eq!(
            value["skippedArtifacts"],
            skipped(&owned, "shared", FOREIGN),
            "{value}"
        );
    }
    assert_eq!([sessions(&configured), sessions(&other)], [0, 1]);
}

#[test]
fn skipped_artifacts_stay_listed_until_the_directory_is_gone() {
    let env = IsolatedNokoEnv::new();
    let configured = configured_store(&env);
    store(&configured, &[("done", Completed)]);
    let kept = artifact(env.artifact_root(), "done");
    mark(&kept, "done", &env.root().join("elsewhere"));
    let args = ["session", "prune"];
    let dry = ["session", "prune", "--dry-run"];
    let first = ok(&env, &args);
    assert_eq!(first["pendingCleanup"], 1, "{first}");
    for value in [ok(&env, &dry), ok(&env, &args), ok(&env, &dry)] {
        assert_eq!(value["pendingCleanup"], 1, "{value}");
        assert_eq!(
            value["skippedArtifacts"],
            skipped(&kept, "done", FOREIGN),
            "{value}"
        );
    }
    let original_config = std::fs::read_to_string(env.config_path()).unwrap();
    let other_artifacts = env.root().join("other-artifacts");
    cli_gc_support::private_dir(&other_artifacts);
    env.set_config(&original_config.replace(
        &format!(
            "artifact_root = {:?}",
            env.artifact_root().to_string_lossy()
        ),
        &format!("artifact_root = {:?}", other_artifacts.to_string_lossy()),
    ));
    let other_value = ok(&env, &dry);
    assert_eq!(other_value["pendingCleanup"], 1, "{other_value}");
    assert_eq!(
        other_value["skippedArtifacts"],
        skipped(&kept, "done", FOREIGN),
        "{other_value}"
    );
    env.set_config(&original_config);
    std::fs::remove_dir_all(kept.parent().unwrap()).unwrap();
    let resolved = ok(&env, &args);
    assert_eq!(resolved["pendingCleanup"], 0, "{resolved}");
    assert!(resolved.get("skippedArtifacts").is_none(), "{resolved}");
}

/// A kept entry must not use up the family limit and block later pruning.
#[test]
fn kept_entries_do_not_block_later_families() {
    let env = IsolatedNokoEnv::new();
    let configured = configured_store(&env);
    store(&configured, &[("aaa", Completed)]);
    let kept = artifact(env.artifact_root(), "aaa");
    mark(&kept, "aaa", &env.root().join("elsewhere"));
    let args = ["session", "prune", "--max-families", "1"];
    ok(&env, &args);
    store(&configured, &[("zzz", Completed)]);
    let value = ok(&env, &args);
    assert_eq!(value["deletedFamilies"], 1, "{value}");
    assert_eq!(sessions(&configured), 0);
}

#[test]
fn prune_only_processes_the_configured_store_and_artifact_root() {
    let env = IsolatedNokoEnv::new();
    let configured = configured_store(&env);
    let other = env.root().join("other-sessions");
    store(&configured, &[("done", Completed)]);
    store(&other, &[("done", Completed)]);
    let owned = artifact(env.artifact_root(), "done");
    let other_file = artifact(&env.root().join("other-artifacts"), "done");
    let value = ok(&env, &["session", "prune"]);
    assert!(value.get("skippedArtifacts").is_none(), "{value}");
    assert_eq!(value["pendingCleanup"], 0, "{value}");
    assert!(!owned.exists(), "{value}");
    assert!(other_file.exists(), "{value}");
    assert_eq!([sessions(&configured), sessions(&other)], [0, 1]);
}

#[test]
fn artifact_owned_by_another_store_is_left_alone() {
    let env = IsolatedNokoEnv::new();
    let configured = configured_store(&env);
    store(&configured, &[("done", Completed)]);
    let file = artifact(env.artifact_root(), "done");
    mark(&file, "done", &env.root().join("other-sessions"));
    let value = ok(&env, &["session", "prune"]);
    assert!(file.exists(), "{value}");
    assert_eq!(
        value["skippedArtifacts"],
        skipped(&file, "done", FOREIGN),
        "{value}"
    );
}

#[test]
fn ownership_marker_decides_before_the_layout_does() {
    let env = IsolatedNokoEnv::new();
    let configured = configured_store(&env);
    let other = env.root().join("other-sessions");
    store(
        &configured,
        &[("foreign", Completed), ("broken", Completed)],
    );
    let foreign = artifact(env.artifact_root(), "foreign");
    mark(&foreign, "foreign", &other);
    let broken = artifact(env.artifact_root(), "broken");
    std::fs::write(broken.parent().unwrap().join(cli_gc_support::MARKER), b"{").unwrap();
    let value = ok(&env, &["session", "prune"]);
    assert!(foreign.exists() && broken.exists(), "{value}");
    let reasons: Vec<_> = value["skippedArtifacts"]
        .as_array()
        .unwrap()
        .iter()
        .map(|entry| entry["reason"].as_str().unwrap())
        .collect();
    assert_eq!(reasons, ["artifactOwnerUnreadable", FOREIGN], "{value}");
    store(&configured, &[("mine", Completed)]);
    let mine = artifact(env.artifact_root(), "mine");
    mark(&mine, "mine", &configured);
    let value = ok(&env, &["session", "prune"]);
    assert!(!mine.exists(), "{value}");
}

#[test]
fn scope_is_a_usage_error_with_a_way_forward() {
    let env = IsolatedNokoEnv::new();
    for scope in [&["--scope", "user"][..], &["--scope=project"]] {
        let args = [&["session", "prune"][..], scope].concat();
        let output = env.command().args(&args).output().unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
        assert_eq!(output.status.code(), Some(2), "{stderr}");
        assert!(
            stderr.contains("session prune does not accept --scope")
                && stderr.contains("configured database"),
            "{stderr}"
        );
    }
    for flag in ["--session-store", "--artifact-root"] {
        let output = env
            .command()
            .args(["session", "prune", flag, "elsewhere"])
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{flag}: {output:?}");
        assert!(String::from_utf8_lossy(&output.stderr).contains(flag));
    }
    assert!(!env.database_path().exists());
}

#[test]
fn help_describes_artifact_ownership() {
    let env = IsolatedNokoEnv::new();
    for (args, expected) in [
        (
            &["session", "prune", "--help"][..],
            ["skippedArtifacts", "--scope is not accepted"],
        ),
        (
            &["gc", "--help"],
            ["configured database", "--scope user|project"],
        ),
        (
            &["gc", "--dry-run", "--help"],
            ["configured database", "--scope user|project"],
        ),
    ] {
        let output = env.command().args(args).output().unwrap();
        let help = String::from_utf8_lossy(&output.stdout).into_owned();
        for text in expected {
            assert!(help.contains(text), "{args:?}: {help}");
        }
    }
}
