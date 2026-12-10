use std::path::Path;
use std::process::{Command, Output};

fn run(home: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .current_dir(home)
        .output()
        .expect("run noko")
}

#[test]
fn model_list_json_shape() {
    let home = tempfile::tempdir().unwrap();
    let output = run(home.path(), &["model", "list", "--output", "json"]);
    assert!(output.status.success(), "{output:?}");
    assert!(output.stderr.is_empty(), "{output:?}");
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let models = value["models"].as_array().expect("model array");
    assert!(!models.is_empty());
    assert!(
        models
            .iter()
            .all(|model| model.get("id").and_then(|v| v.as_str()).is_some())
    );
}

#[test]
fn provider_save_rejects_reserved_id() {
    let home = tempfile::tempdir().unwrap();
    let output = run(
        home.path(),
        &["provider", "save", "codex", "--driver", "codex"],
    );
    assert_eq!(output.status.code(), Some(2), "{output:?}");
    assert!(output.stdout.is_empty(), "{output:?}");
    assert!(!output.stderr.is_empty());
}

#[cfg(unix)]
#[test]
fn provider_refresh_is_passive() {
    use std::os::unix::fs::PermissionsExt;
    let home = tempfile::tempdir().unwrap();
    let bin = home.path().join("bin");
    std::fs::create_dir(&bin).unwrap();
    let log = home.path().join("argv");
    let fake = bin.join("codex");
    std::fs::write(
        &fake,
        format!(
            "#!/bin/sh\nprintf '%s\\n' \"$@\" >> '{}'\nprintf 'fake 1.0\\n'\n",
            log.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o700)).unwrap();
    let saved = run(
        home.path(),
        &["provider", "save", "fixture", "--driver", "codex"],
    );
    assert!(saved.status.success(), "{saved:?}");
    // Heavy concurrent builds can exhaust the passive probe's fixed deadline
    // before the fake process starts. Retry while still requiring an invocation.
    for _ in 0..3 {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["provider", "refresh", "fixture"])
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .env("PATH", &bin)
            .current_dir(home.path())
            .output()
            .unwrap();
        assert!(output.status.success(), "{output:?}");
        assert!(String::from_utf8_lossy(&output.stdout).contains("availability:"));
        if std::fs::read_to_string(&log).is_ok_and(|args| !args.is_empty()) {
            break;
        }
    }

    let args = std::fs::read_to_string(log).expect("fake binary was invoked");
    assert!(!args.is_empty());
    assert!(args.lines().all(|arg| arg == "--version"), "{args:?}");
}

#[test]
fn provider_remove_roundtrip() {
    let home = tempfile::tempdir().unwrap();
    let saved = run(
        home.path(),
        &[
            "provider",
            "save",
            "fixture",
            "--driver",
            "codex",
            "--model",
            "fixture-model",
        ],
    );
    assert!(saved.status.success(), "{saved:?}");
    let listed = run(home.path(), &["provider", "list", "--output", "json"]);
    assert!(listed.status.success(), "{listed:?}");
    let envelope: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
    assert!(
        envelope["providers"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row.to_string().contains("fixture"))
    );
    let shown = run(home.path(), &["provider", "show", "fixture"]);
    assert!(shown.status.success(), "{shown:?}");
    assert!(String::from_utf8_lossy(&shown.stdout).contains("fixture"));
    assert!(String::from_utf8_lossy(&shown.stdout).contains("models:"));
    let removed = run(home.path(), &["provider", "remove", "fixture"]);
    assert!(removed.status.success(), "{removed:?}");
    let shown = run(home.path(), &["provider", "show", "fixture"]);
    assert_eq!(shown.status.code(), Some(1), "{shown:?}");
}

#[test]
fn missing_provider_is_runtime_failure_and_bad_arguments_are_usage_errors() {
    let home = tempfile::tempdir().unwrap();
    for action in ["show", "refresh", "remove"] {
        let missing = run(home.path(), &["provider", action, "missing-fixture"]);
        assert_eq!(missing.status.code(), Some(1), "{action}: {missing:?}");
        assert!(String::from_utf8_lossy(&missing.stderr).contains("provider_unknown"));
        let malformed = run(home.path(), &["provider", action]);
        if action != "refresh" {
            assert_eq!(malformed.status.code(), Some(2), "{action}: {malformed:?}");
        }
    }
}

#[test]
fn model_show_unknown_fails() {
    let home = tempfile::tempdir().unwrap();
    let output = run(home.path(), &["model", "show", "unknown-fixture-model"]);
    assert!(!output.status.success(), "{output:?}");
    assert!(output.stdout.is_empty(), "{output:?}");
    assert!(!output.stderr.is_empty());
}

#[test]
fn text_output_is_human_readable_and_duplicate_output_is_rejected() {
    let home = tempfile::tempdir().unwrap();
    let text = run(home.path(), &["model", "list", "--output", "text"]);
    assert!(text.status.success(), "{text:?}");
    let text = String::from_utf8(text.stdout).unwrap();
    assert!(text.contains("id:"));
    assert!(!text.trim_start().starts_with('['));
    let repeated = run(
        home.path(),
        &["model", "list", "--output", "text", "--output", "json"],
    );
    assert_eq!(repeated.status.code(), Some(2), "{repeated:?}");
    assert!(repeated.stdout.is_empty());
    assert!(!repeated.stderr.is_empty());
}

#[test]
fn provider_add_and_update_persist_supported_options() {
    let home = tempfile::tempdir().unwrap();
    let added = run(
        home.path(),
        &[
            "provider",
            "add",
            "--id",
            "fixture-api",
            "--driver",
            "openai",
            "--api-key-env",
            "FIRST_KEY",
            "--label",
            "First label",
            "--custom-model",
            "model-one",
        ],
    );
    assert!(added.status.success(), "{added:?}");
    let updated = run(
        home.path(),
        &[
            "provider",
            "update",
            "fixture-api",
            "--api-key-env",
            "SECOND_KEY",
            "--label",
            "Second label",
            "--clear-custom-models",
            "--custom-model",
            "model-two",
        ],
    );
    assert!(updated.status.success(), "{updated:?}");
    let shown = run(home.path(), &["provider", "show", "fixture-api"]);
    assert!(shown.status.success(), "{shown:?}");
    let shown = String::from_utf8_lossy(&shown.stdout);
    assert!(shown.contains("SECOND_KEY"));
    assert!(shown.contains("Second label"));
    assert!(shown.contains("model-two"));
    assert!(!shown.contains("model-one"));
    let args = ["provider", "update", "fixture-api"];
    let rejected = run(home.path(), &args);
    assert_eq!(rejected.status.code(), Some(2), "{args:?}: {rejected:?}");
}
