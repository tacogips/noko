#![cfg(unix)]
#[path = "support/short_socket.rs"]
mod short_socket;
use serde_json::Value;
use std::{
    path::Path,
    process::{Command, Output},
};

struct Harness {
    root: tempfile::TempDir,
}
impl Harness {
    fn new() -> Self {
        Self {
            root: short_socket::home(),
        }
    }
    fn command(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .env_clear()
            .env("HOME", self.root.path().canonicalize().unwrap())
            .current_dir(self.root.path().canonicalize().unwrap())
            .args(args)
            .output()
            .unwrap()
    }
    fn install(&self) {
        let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/plugin-action");
        let result = self.command(&[
            "node",
            "install",
            "fixture-action",
            "--scope",
            "project",
            "--source",
            source.to_str().unwrap(),
        ]);
        assert!(result.status.success(), "{result:?}");
    }
}

#[test]
fn call_step_resume_with_mock_scenario_is_usage_error() {
    let h = Harness::new();
    let workflow = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    let scenario = h.root.path().join("scenario.json");
    std::fs::write(
        &scenario,
        r#"{"mode":"strict","nodes":{"one":[{"output":{}}],"two":[{"output":{}}]}}"#,
    )
    .unwrap();
    let output = h.command(&[
        "call-step",
        workflow.to_str().unwrap(),
        "two",
        "--mock-scenario",
        scenario.to_str().unwrap(),
        "--resume-step-exec",
        "some-execution",
    ]);
    assert_eq!(output.status.code(), Some(2), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stderr)
            .contains("agent resume cannot be combined with --mock-scenario")
    );
}

#[test]
fn rrun_sandbox_native_backend_assertion() {
    let h = Harness::new();
    let native = if cfg!(target_os = "macos") {
        "seatbelt"
    } else {
        "bubblewrap"
    };
    let output = h.command(&["rrun", "noko/json-compose", "--sandbox", native]);
    assert_eq!(output.status.code(), Some(2), "{output:?}");
}
#[test]
fn rrun_sandbox_rejects_container_value() {
    let h = Harness::new();
    let output = h.command(&["rrun", "noko/json-compose", "--sandbox", "container"]);
    assert_eq!(output.status.code(), Some(2), "{output:?}");
}
#[test]
fn rrun_sandbox_auto_accepts_builtin() {
    let h = Harness::new();
    let output = h.command(&[
        "rrun",
        "noko/json-compose",
        "--sandbox",
        "auto",
        "--config",
        r#"{"payload":{"value":7}}"#,
        "--output",
        "json",
    ]);
    assert!(output.status.success(), "{output:?}");
    let value: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["output"]["value"], 7);
}
#[test]
fn rrun_sandbox_options_timeout_narrows() {
    let h = Harness::new();
    let output = h.command(&[
        "rrun",
        "noko/json-compose",
        "--sandbox-options",
        r#"{"timeoutMs":10000}"#,
        "--config",
        r#"{"payload":{"value":7}}"#,
        "--output",
        "json",
    ]);
    assert!(output.status.success(), "{output:?}");
    let value: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["output"]["value"], 7);
    let invalid = h.command(&[
        "rrun",
        "noko/json-compose",
        "--sandbox-options",
        r#"{"timeoutMs":10000,"extra":true}"#,
    ]);
    assert_eq!(invalid.status.code(), Some(2), "{invalid:?}");
}
#[test]
#[cfg(any(target_os = "macos", target_os = "linux"))]
fn rrun_sandbox_timeout_stops_slow_action() {
    use std::os::unix::fs::PermissionsExt;
    let h = Harness::new();
    let source = h.root.path().canonicalize().unwrap().join("slow-action");
    std::fs::create_dir_all(source.join("bin")).unwrap();
    std::fs::write(
        source.join("noko-plugin.toml"),
        include_str!("fixtures/plugin-action/noko-plugin.toml"),
    )
    .unwrap();
    let program = source.join("bin/fixture-action");
    std::fs::write(
        &program,
        "#!/bin/sh\n/bin/sleep 2\nprintf '%s\\n' '{\"value\":42}'\n",
    )
    .unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
    let install = h.command(&[
        "node",
        "install",
        "fixture-action",
        "--scope",
        "project",
        "--source",
        source.to_str().unwrap(),
    ]);
    assert!(install.status.success(), "{install:?}");
    let normal = h.command(&["rrun", "noko/fixture-action", "--output", "json"]);
    assert!(normal.status.success(), "{normal:?}");
    let start = std::time::Instant::now();
    let limited = h.command(&[
        "rrun",
        "noko/fixture-action",
        "--sandbox-options",
        r#"{"timeoutMs":100}"#,
        "--output",
        "json",
    ]);
    assert!(!limited.status.success(), "{limited:?}");
    assert!(
        start.elapsed() < std::time::Duration::from_secs(2),
        "timeout did not narrow execution: {limited:?}"
    );
}

#[test]
fn rrun_plugin_bin_deny_blocks_installed_action() {
    let h = Harness::new();
    h.install();
    let output = h.command(&[
        "rrun",
        "noko/fixture-action",
        "--sandbox-deny-plugin-bin",
        "fixture-action",
    ]);
    assert_eq!(output.status.code(), Some(2), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("plugin executable is denied by policy")
    );
}
#[test]
fn rrun_plugin_max_tier_read_blocks_unknown_tier() {
    let h = Harness::new();
    h.install();
    let output = h.command(&[
        "rrun",
        "noko/fixture-action",
        "--sandbox-plugin-max-tier",
        "read",
    ]);
    assert_eq!(output.status.code(), Some(2), "{output:?}");
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("plugin executable exceeds maximum tier")
    );
}
#[test]
#[cfg(any(target_os = "macos", target_os = "linux"))]
fn rrun_plugin_allow_and_deny_policy() {
    let h = Harness::new();
    h.install();
    let allowed = h.command(&[
        "rrun",
        "noko/fixture-action",
        "--sandbox",
        "auto",
        "--sandbox-allow-plugin-bin",
        "fixture-action",
        "--sandbox-plugin-max-tier",
        "admin",
        "--output",
        "json",
    ]);
    assert!(allowed.status.success(), "{allowed:?}");
    let denied = h.command(&[
        "rrun",
        "noko/fixture-action",
        "--sandbox-allow-plugin-bin",
        "fixture-action",
        "--sandbox-deny-plugin-bin",
        "fixture-action",
    ]);
    assert_eq!(denied.status.code(), Some(2), "{denied:?}");
    assert!(
        String::from_utf8_lossy(&denied.stderr).contains("plugin executable is denied by policy")
    );
    let missing = h.command(&[
        "rrun",
        "noko/fixture-action",
        "--sandbox-allow-plugin-bin",
        "other",
    ]);
    assert_eq!(missing.status.code(), Some(2), "{missing:?}");
    assert!(
        String::from_utf8_lossy(&missing.stderr).contains("plugin executable is denied by policy")
    );
}
#[test]
#[cfg(any(target_os = "macos", target_os = "linux"))]
fn installed_plugin_action_runs_end_to_end() {
    let h = Harness::new();
    h.install();
    let output = h.command(&["rrun", "noko/fixture-action", "--output", "json"]);
    assert!(output.status.success(), "{output:?}");
    let value: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["output"], serde_json::json!({"value":42}));
}

#[test]
#[cfg(any(target_os = "macos", target_os = "linux"))]
fn standalone_workflow_runs_installed_plugin_with_scoped_listener() {
    let h = Harness::new();
    h.install();
    let flow = h.root.path().join(".noko/workflows/fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(flow.join("workflow.json"), r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"fixture-action/run","config":{}}],"steps":[{"id":"run","nodeId":"run"}]}"#).unwrap();
    let output = h.command(&["run", "fixture", "--output", "json"]);
    assert!(output.status.success(), "{output:?}");
    // One-shot hosting is silent: callers parse stderr as the error object.
    assert!(!String::from_utf8_lossy(&output.stderr).contains("Plugin API:"));
    let value: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["status"], "completed", "{value}");
}

mod registry_tests {
    use noko_pkg::archive::{ArchiveMethod, pack_package_archive};
    use ring::{
        digest,
        rand::SystemRandom,
        signature::{Ed25519KeyPair, KeyPair},
    };
    use serde_json::json;
    use std::{
        fs,
        os::unix::fs::PermissionsExt,
        path::Path,
        process::{Command, Output},
    };
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };

    fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|b| format!("{b:02x}")).collect()
    }
    fn sha(bytes: &[u8]) -> String {
        format!(
            "sha256:{}",
            hex(digest::digest(&digest::SHA256, bytes).as_ref())
        )
    }
    fn private_file(path: &Path, data: &str) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::set_permissions(path.parent().unwrap(), fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(path, data).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
    }

    struct RegistryFixture {
        _root: tempfile::TempDir,
        home: std::path::PathBuf,
        work: std::path::PathBuf,
        index: serde_json::Value,
        archive: Vec<u8>,
        key: String,
    }
    impl RegistryFixture {
        fn new(
            extra: &str,
            archive_manifest_differs: bool,
            bad_archive: bool,
            trusted: bool,
        ) -> Self {
            let root = tempfile::tempdir().unwrap();
            let base = root.path().canonicalize().unwrap();
            let home = base.join("home");
            let work = base.join("work");
            let source = base.join("source");
            fs::create_dir_all(&home).unwrap();
            fs::create_dir_all(&work).unwrap();
            fs::create_dir_all(source.join("bin")).unwrap();
            let manifest = format!(
                "id='fixture'\nname='Fixture'\nversion='1.0.0'\n[[commands]]\nname='reader'\nexecutable='bin/run'\nflags=[]\n{extra}\n[[commands]]\nname='cat'\nexecutable='bin/cat'\nflags=[]\n"
            );
            let archived = if archive_manifest_differs {
                manifest.replace("Fixture", "Different")
            } else {
                manifest.clone()
            };
            fs::write(source.join("noko-plugin.toml"), archived).unwrap();
            for (name, content) in [
                ("run", "#!/bin/sh\nexit 37\n"),
                ("cat", "#!/bin/sh\n/bin/cat\n"),
            ] {
                let file = source.join("bin").join(name);
                fs::write(&file, content).unwrap();
                fs::set_permissions(file, fs::Permissions::from_mode(0o700)).unwrap();
            }
            let archive_path = base.join("fixture.nokopkg");
            pack_package_archive(&source, &archive_path, ArchiveMethod::Store, None).unwrap();
            let archive = fs::read(archive_path).unwrap();
            let archive_sha = if bad_archive {
                sha(b"different archive")
            } else {
                sha(&archive)
            };
            let manifest_sha = sha(manifest.as_bytes());
            let pkcs8 = Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).unwrap();
            let signing = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
            let public = signing.public_key().as_ref();
            let key_id = hex(digest::digest(&digest::SHA256, public).as_ref());
            let message = format!(
                "noko-plugin-release-v1\nmain\nfixture\n1.0.0\nany\n{manifest_sha}\n{archive_sha}\n1\n"
            );
            let signature = hex(signing.sign(message.as_bytes()).as_ref());
            let index = json!({"registry":{"id":"main"},"packages":[{"name":"fixture","directory":"packages/fixture","archiveURL":"https://catalog.example/archives/fixture-1.0.0.nokopkg","archiveSHA256":archive_sha,"pluginRelease":{"registryId":"main","pluginId":"fixture","version":"1.0.0","target":"any","manifestSHA256":manifest_sha,"archiveSHA256":archive_sha,"catalogSerial":1,"manifest":manifest,"signatures":[{"keyId":key_id,"algorithm":"ed25519","signature":signature}]}}]});
            let key = if trusted {
                hex(public)
            } else {
                "ab".repeat(32)
            };
            Self {
                _root: root,
                home,
                work,
                index,
                archive,
                key,
            }
        }
        fn config(&self, suffix: &str) {
            let registry = self.work.join("registry");
            fs::create_dir_all(&registry).unwrap();
            fs::write(registry.join("registry-index.json"), self.index.to_string()).unwrap();
            let config = json!({"registries":[{"id":"main", "url":"https://github.com/example/fixture", "localPath":registry}]}).to_string();
            private_file(
                &self.work.join(".noko/workflow-packages/registries.json"),
                &config,
            );
            private_file(
                &self.home.join(".noko/config.toml"),
                &format!(
                    "[plugin.catalog]\nregistry_id='main'\nurl='https://catalog.example/index.json'\nkeys=['ed25519:{}']\n{suffix}",
                    self.key
                ),
            );
        }
        fn run(&self, server: &MockServer, args: &[&str]) -> Output {
            Command::new(env!("CARGO_BIN_EXE_noko"))
                .args(args)
                .env("HOME", &self.home)
                .env("NOKO_TEST_REGISTRY_RAW_ORIGIN", server.uri())
                .env(
                    "NOKO_PLUGIN_REGISTRY_URL",
                    format!("{}/index.json", server.uri()),
                )
                .current_dir(&self.work)
                .output()
                .unwrap()
        }
        fn clean_staging(&self) {
            let tmp = self.home.join(".noko/plugin-staging");
            assert!(!tmp.exists() || fs::read_dir(tmp).unwrap().next().is_none());
        }
        async fn mocks(&self, server: &MockServer, indexes: u64, archives: u64) {
            Mock::given(method("GET"))
                .and(path("/index.json"))
                .respond_with(ResponseTemplate::new(200).set_body_json(&self.index))
                .expect(indexes)
                .mount(server)
                .await;
            Mock::given(method("GET"))
                .and(path("/archives/fixture-1.0.0.nokopkg"))
                .respond_with(ResponseTemplate::new(200).set_body_bytes(self.archive.clone()))
                .expect(archives)
                .mount(server)
                .await;
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn node_install_registry_archive() {
        let server = MockServer::start().await;
        let f = RegistryFixture::new(
            "[[actions]]\nname='read'\nexecutable='bin/run'\nworkflow_ids=['noko/fixture-read']",
            false,
            false,
            true,
        );
        f.config("");
        f.mocks(&server, 1, 1).await;
        let result = f.run(
            &server,
            &[
                "node",
                "install",
                "fixture",
                "--registry",
                "main",
                "--scope",
                "user",
            ],
        );
        assert!(result.status.success(), "{result:?}");
        f.clean_staging();
        let list = f.run(
            &server,
            &["node", "list", "--scope", "user", "--output", "json"],
        );
        assert!(list.status.success(), "{list:?}");
        assert!(String::from_utf8_lossy(&list.stdout).contains("noko/fixture-read"));
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn node_search_list_cached_registry() {
        let server = MockServer::start().await;
        let mut fixture = RegistryFixture::new("", false, false, true);
        fixture.index["packages"][0]["workflowIds"] = json!(["noko/fixture-read"]);
        fixture.config("");
        fixture.mocks(&server, 0, 0).await;
        for action in ["search", "list"] {
            let output = fixture.run(
                &server,
                &[
                    "node",
                    action,
                    "fixture",
                    "--registry",
                    "main",
                    "--output",
                    "json",
                ],
            );
            assert!(output.status.success(), "{output:?}");
            let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
            let ids: Vec<String> = serde_json::from_value(value["nodes"].clone()).unwrap();
            assert!(ids.iter().any(|id| id == "noko/fixture-read"), "{ids:?}");
        }
    }
    #[tokio::test(flavor = "multi_thread")]
    async fn node_search_list_registry_refresh_mock() {
        let server = MockServer::start().await;
        let mut fixture = RegistryFixture::new("", false, false, true);
        fixture.index["packages"][0]["workflowIds"] = json!(["noko/fixture-read"]);
        fixture.config("");
        Mock::given(method("GET"))
            .and(path("/example/fixture/main/registry-index.json"))
            .respond_with(ResponseTemplate::new(200).set_body_json(&fixture.index))
            .expect(2)
            .mount(&server)
            .await;
        for action in ["search", "list"] {
            let output = fixture.run(
                &server,
                &[
                    "node",
                    action,
                    "fixture",
                    "--registry",
                    "main",
                    "--refresh",
                    "--output",
                    "json",
                ],
            );
            assert!(output.status.success(), "{output:?}");
            let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
            let ids: Vec<String> = serde_json::from_value(value["nodes"].clone()).unwrap();
            assert!(ids.iter().any(|id| id == "noko/fixture-read"), "{ids:?}");
        }
    }
}
