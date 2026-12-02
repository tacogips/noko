use std::process::Command;

#[cfg(unix)]
fn linked_plugin(home: &std::path::Path, commands: &str) -> tempfile::TempDir {
    use std::os::unix::fs::PermissionsExt;
    let source = tempfile::tempdir().expect("plugin source");
    std::fs::create_dir(source.path().join("bin")).unwrap();
    let binary = source.path().join("bin/run");
    std::fs::write(
        &binary,
        "#!/bin/sh\n[ \"$1\" = forwarded ] || exit 42\nexit 37\n",
    )
    .unwrap();
    std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::write(
        source.path().join("noko-plugin.toml"),
        format!("id='fixture'\nname='Fixture'\nversion='1.0.0'\n{commands}"),
    )
    .unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "link"])
        .arg(source.path().canonicalize().unwrap())
        .env("HOME", home.canonicalize().unwrap())
        .current_dir(home.canonicalize().unwrap())
        .output()
        .expect("link fixture");
    assert!(output.status.success(), "{output:?}");
    source
}

#[test]
fn plugin_search_lists_official() {
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "search", "gmail"])
        .output()
        .expect("run plugin search");
    assert!(output.status.success(), "{output:?}");
    assert!(String::from_utf8_lossy(&output.stdout).contains("gmail"));
}

#[tokio::test]
async fn plugin_exec_offline_zero_network() {
    let server = wiremock::MockServer::start().await;
    wiremock::Mock::given(wiremock::matchers::any())
        .respond_with(wiremock::ResponseTemplate::new(200))
        .expect(0)
        .mount(&server)
        .await;
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "exec", "example", "--offline"])
        .env("HOME", home.path().canonicalize().unwrap())
        .env("NOKO_PLUGIN_REGISTRY_URL", server.uri())
        .current_dir(project.path().canonicalize().unwrap())
        .output()
        .expect("run plugin exec");
    assert_eq!(output.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("not found"),
        "{output:?}"
    );
}

#[cfg(target_os = "macos")]
#[test]
fn plugin_exec_child_exit_passthrough() {
    let home = tempfile::tempdir().unwrap();
    let source = linked_plugin(
        home.path(),
        "[[commands]]\nname='reader'\nexecutable='bin/run'\nflags=[]\n",
    );
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "exec", "reader", "--", "forwarded"])
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(source.path().canonicalize().unwrap())
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(37), "{output:?}");
}

/// PluginSystem.lean: `effectiveExecConfig_project_cannot_relax_denials`.
#[test]
fn plugin_config_project_cannot_allow() {
    let home = tempfile::tempdir().expect("home");
    let project = tempfile::tempdir().expect("project");
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "config", "allow", "writer", "--scope", "project"])
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(project.path().canonicalize().unwrap())
        .output()
        .expect("run config");
    assert!(!output.status.success());
    assert!(!project.path().join(".noko/config.toml").exists());
}

/// PluginSystem.lean: `effectiveExecConfig_project_cannot_disable_sandbox`.
#[test]
fn plugin_config_set_sandbox_user_only() {
    let home = tempfile::tempdir().expect("home");
    let project = tempfile::tempdir().expect("project");
    let release = format!("fixture@1.2.3+sha256:{}", "a".repeat(64));
    for scope in ["project", "user"] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args([
                "plugin",
                "config",
                "set-sandbox",
                &release,
                "off",
                "--scope",
                scope,
            ])
            .env("HOME", home.path().canonicalize().unwrap())
            .current_dir(project.path().canonicalize().unwrap())
            .output()
            .expect("run config");
        assert!(!output.status.success());
        let stderr = String::from_utf8_lossy(&output.stderr);
        let expected = if scope == "project" {
            "project configuration cannot relax execution policy"
        } else {
            "sandbox opt-out requires an approved immutable release"
        };
        assert!(stderr.contains(expected), "{stderr}");
    }
    for invalid in [
        "unapproved",
        "fixture@1.2.3+sha256:abc",
        "fixture@bad+sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "fixture@1.2.3+sha256:zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["plugin", "config", "set-sandbox", invalid, "on"])
            .env("HOME", home.path().canonicalize().unwrap())
            .current_dir(project.path().canonicalize().unwrap())
            .output()
            .expect("run config");
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("invalid release ID"),
            "{output:?}"
        );
    }
    assert!(!project.path().join(".noko/config.toml").exists());
    assert!(!home.path().join(".noko/config.toml").exists());
}

#[cfg(unix)]
#[test]
fn plugin_exec_list() {
    let home = tempfile::tempdir().unwrap();
    let source = linked_plugin(
        home.path(),
        "[[commands]]\nname='reader'\nexecutable='bin/run'\nflags=[]\n",
    );
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "exec", "--list"])
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(source.path().canonicalize().unwrap())
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    assert!(String::from_utf8_lossy(&output.stdout).contains("reader"));
}

/// PluginSystem.lean: `isDeniedCommand_blocks_whole_command` and
/// `isDeniedCommand_blocks_subcommand_after_global_flag`.
#[cfg(unix)]
#[tokio::test]
async fn plugin_exec_denied_before_download() {
    let server = wiremock::MockServer::start().await;
    wiremock::Mock::given(wiremock::matchers::any())
        .respond_with(wiremock::ResponseTemplate::new(200))
        .expect(0)
        .mount(&server)
        .await;
    let home = tempfile::tempdir().unwrap();
    let source = linked_plugin(
        home.path(),
        "[[commands]]\nname='reader'\nexecutable='bin/run'\nargs=['digest']\nflags=[]\n",
    );
    let denied = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "config", "deny", "reader digest"])
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(source.path().canonicalize().unwrap())
        .output()
        .unwrap();
    assert!(denied.status.success(), "{denied:?}");
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "exec", "reader", "--", "extra"])
        .env("HOME", home.path().canonicalize().unwrap())
        .env("NOKO_PLUGIN_REGISTRY_URL", server.uri())
        .current_dir(source.path().canonicalize().unwrap())
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("denied"),
        "{output:?}"
    );
}

/// PluginSystem.lean: `packageCommandMatches_empty_when_no_commands`.
#[cfg(unix)]
#[test]
fn plugin_without_commands_fails_closed() {
    let home = tempfile::tempdir().unwrap();
    let source = linked_plugin(home.path(), "");
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "exec", "fixture"])
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(source.path().canonicalize().unwrap())
        .output()
        .unwrap();
    assert!(!output.status.success());
}

/// Local registry dry runs inspect pinned metadata without installing a package.
#[tokio::test]
async fn plugin_download_dry_run_writes_nothing() {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let work = root.path().join("work");
    let registry = root.path().join("registry");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(work.join(".noko/workflow-packages")).unwrap();
    std::fs::create_dir_all(&registry).unwrap();
    let config =
        serde_json::json!({"registries": [{"id": "fixture", "url": "https://github.com/example/fixture", "localPath": registry}]})
            .to_string();
    let index = serde_json::json!({"packages": [{"name": "fixture", "directory": "packages/fixture", "kind": "plugin", "archiveURL": "https://example.invalid/fixture.nokopkg", "archiveSHA256": format!("sha256:{}", "a".repeat(64))}]}).to_string();
    let config_path = work.join(".noko/workflow-packages/registries.json");
    let index_path = registry.join("registry-index.json");
    std::fs::write(&config_path, &config).unwrap();
    std::fs::write(&index_path, &index).unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "download", "fixture", "--dry-run"])
        .env("HOME", &home)
        .current_dir(&work)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    assert_eq!(std::fs::read_to_string(config_path).unwrap(), config);
    assert_eq!(std::fs::read_to_string(index_path).unwrap(), index);
    assert_eq!(std::fs::read_dir(home).unwrap().count(), 0);
    assert_eq!(std::fs::read_dir(registry).unwrap().count(), 1);
    assert!(!work.join(".noko/plugins").exists());
}

#[test]
fn plugin_invalid_id_is_usage() {
    for args in [
        vec!["plugin", "download", "INVALID!"],
        vec!["plugin", "action", "INVALID!", "read"],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(args)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(2), "{output:?}");
    }
}
