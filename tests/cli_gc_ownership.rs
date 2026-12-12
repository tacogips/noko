//! `gc` scope conflicts, artifact ownership, and kept directories.
#![cfg(unix)]
#![forbid(unsafe_code)]
mod cli_gc_support;
mod common;
use cli_gc_support::{artifact, mark, sessions, skipped, store};
use common::config_db::IsolatedNokoEnv;
use noko_session::SessionStatus::Completed;
use std::path::PathBuf;

const AGE: [&str; 2] = ["--results-max-age-days", "1"];

#[test]
fn narrow_scope_with_an_explicit_store_is_a_usage_error() {
    let env = common::config_db::IsolatedNokoEnv::new();
    for scope in ["user", "project"] {
        for value in ["elsewhere", ""] {
            let args = [
                &["gc", "--scope", scope, "--session-store", value][..],
                &AGE,
            ]
            .concat();
            let output = env.command().args(&args).output().unwrap();
            let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
            assert_eq!(output.status.code(), Some(2), "{scope}: {stderr}");
            assert!(stderr.contains("--session-store"), "{stderr}");
        }
    }
    assert!(!env.database_path().exists());
}

fn configured_store(env: &IsolatedNokoEnv) -> PathBuf {
    let store_path = env.root().join("sessions");
    store(&store_path, &[("done", Completed)]);
    let database = store_path.join("runtime-message-log.sqlite");
    let config = env.default_config_toml().replace(
        &format!(
            "database = {:?}",
            env.database_path().to_string_lossy().as_ref()
        ),
        &format!("database = {:?}", database.to_string_lossy().as_ref()),
    );
    env.set_config(&config);
    store_path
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
fn kept_directories_stay_pending_and_listed() {
    let env = IsolatedNokoEnv::new();
    let store_path = configured_store(&env);
    let kept = artifact(env.artifact_root(), "done");
    mark(&kept, "done", &env.root().join("elsewhere"));
    let args = [&["gc", "--scope", "user"][..], &AGE].concat();
    let dry = [&args[..], &["--dry-run"]].concat();
    let expected = skipped(&kept, "done", "artifactOwnedByAnotherStore");
    ok(&env, &args);
    for value in [ok(&env, &dry), ok(&env, &args), ok(&env, &dry)] {
        let target = &value["targets"][0];
        assert_eq!(target["results"]["pendingCleanupCount"], 1, "{value}");
        assert_eq!(target["skippedArtifacts"], expected, "{value}");
    }
    let value = ok(&env, &["gc", "--scope", "user", "--dry-run"]);
    assert_eq!(value["targets"][0]["skippedArtifacts"], expected, "{value}");
    std::fs::remove_dir_all(kept.parent().unwrap()).unwrap();
    let value = ok(&env, &args);
    let target = &value["targets"][0];
    assert_eq!(target["results"]["pendingCleanupCount"], 0, "{value}");
    assert!(target.get("skippedArtifacts").is_none(), "{value}");
    assert_eq!(sessions(&store_path), 0);
}

#[test]
fn marker_of_another_store_protects_a_directory_in_an_owned_root() {
    let env = IsolatedNokoEnv::new();
    let store_path = configured_store(&env);
    let file = artifact(env.artifact_root(), "done");
    mark(&file, "done", &env.root().join("elsewhere"));
    let value = ok(&env, &[&["gc", "--scope", "user"][..], &AGE].concat());
    assert!(file.exists(), "{value}");
    assert_eq!(
        value["targets"][0]["skippedArtifacts"],
        skipped(&file, "done", "artifactOwnedByAnotherStore"),
        "{value}"
    );
    assert_eq!(sessions(&store_path), 0);
}
