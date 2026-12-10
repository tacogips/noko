use std::{
    path::Path,
    process::{Command, Output},
};

fn run(home: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .env_remove("NOKO_SYNTHETIC_TEST_KEY")
        .current_dir(home)
        .output()
        .expect("run noko")
}

#[test]
fn repeated_custom_models_are_deduplicated_and_remove_prints_list() {
    let home = tempfile::Builder::new()
        .prefix("nk-agents2-")
        .tempdir_in("/private/tmp")
        .unwrap();
    let home = home.path();
    let added = run(
        home,
        &[
            "provider",
            "add",
            "--id",
            "fixture",
            "--driver",
            "codex",
            "--custom-model",
            "model-one",
            "--custom-model",
            "model-one",
        ],
    );
    assert!(added.status.success(), "{added:?}");
    assert!(added.stdout.is_empty());
    let updated = run(
        home,
        &[
            "provider",
            "update",
            "fixture",
            "--custom-model",
            "model-one",
            "--custom-model",
            "model-two",
            "--custom-model",
            "model-two",
        ],
    );
    assert!(updated.status.success(), "{updated:?}");
    assert!(updated.stdout.is_empty());
    let listed = run(home, &["provider", "list", "--output", "json"]);
    assert!(listed.status.success(), "{listed:?}");
    let json: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
    let fixture = json["providers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == "fixture")
        .unwrap();
    let ids: Vec<_> = fixture["custom_models"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["id"].as_str().unwrap())
        .collect();
    assert_eq!(ids, ["model-one", "model-two"]);
    let other = run(
        home,
        &["provider", "add", "--id", "remaining", "--driver", "codex"],
    );
    assert!(other.status.success(), "{other:?}");
    let removed = run(home, &["provider", "remove", "fixture"]);
    assert!(removed.status.success(), "{removed:?}");
    assert!(removed.stderr.is_empty());
    let stdout = String::from_utf8(removed.stdout).unwrap();
    assert!(!stdout.contains("fixture"));
    assert!(stdout.contains("id:"));
    assert!(stdout.contains("remaining"));
}

#[test]
fn refresh_prints_availability_report() {
    let home = tempfile::Builder::new()
        .prefix("nk-agents2-")
        .tempdir_in("/private/tmp")
        .unwrap();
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
            "NOKO_SYNTHETIC_TEST_KEY",
        ],
    );
    assert!(added.status.success(), "{added:?}");
    let refreshed = run(home.path(), &["provider", "refresh", "fixture-api"]);
    assert!(refreshed.status.success(), "{refreshed:?}");
    assert!(refreshed.stderr.is_empty());
    let stdout = String::from_utf8(refreshed.stdout).unwrap();
    assert!(stdout.contains("fixture-api"));
    assert!(stdout.contains("availability:"));
}

#[test]
fn unsupported_account_and_proxy_options_fail_closed() {
    let home = tempfile::Builder::new()
        .prefix("nk-agents2-")
        .tempdir_in("/private/tmp")
        .unwrap();
    for option in ["--account", "--provider-name", "--provider-proxy"] {
        let result = run(
            home.path(),
            &[
                "provider",
                "add",
                "--id",
                "fixture",
                "--driver",
                "codex",
                option,
                "synthetic",
            ],
        );
        assert_eq!(result.status.code(), Some(2), "{option}: {result:?}");
        assert!(result.stdout.is_empty());
        assert!(!result.stderr.is_empty());
    }
}
