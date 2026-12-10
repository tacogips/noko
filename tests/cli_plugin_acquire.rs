#![cfg(unix)]
#[path = "support/short_socket.rs"]
mod short_socket;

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

struct Fixture {
    _root: tempfile::TempDir,
    home: std::path::PathBuf,
    work: std::path::PathBuf,
    index: serde_json::Value,
    archive: Vec<u8>,
    key: String,
}
impl Fixture {
    fn new(extra: &str, archive_manifest_differs: bool, bad_archive: bool, trusted: bool) -> Self {
        let root = short_socket::home();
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
            .env("NOKO_STATE_DIR", self.home.join("state"))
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
async fn download_installs_and_cleans_stage() {
    let server = MockServer::start().await;
    let f = Fixture::new("", false, false, true);
    f.config("");
    f.mocks(&server, 1, 1).await;
    let result = f.run(&server, &["plugin", "download", "fixture"]);
    assert!(result.status.success(), "{result:?}");
    f.clean_staging();
    let serial = f.home.join(".noko/plugins/catalog-serials.json");
    assert_eq!(
        fs::metadata(&serial).unwrap().permissions().mode() & 0o777,
        0o600
    );
    let list = || {
        let output = f.run(&server, &["plugin", "list", "--output", "json"]);
        assert!(output.status.success(), "{output:?}");
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()
    };
    assert_eq!(
        list(),
        json!([{ "name": "fixture", "version": "1.0.0", "state": "enabled", "source": "installed" }])
    );
    let release = format!("fixture@1.0.0+{}", sha(&f.archive));
    for value in ["false", "true"] {
        let result = f.run(
            &server,
            &[
                "plugin",
                "config",
                "set-sandbox",
                value,
                "--release",
                &release,
            ],
        );
        assert!(result.status.success(), "{result:?}");
        let receipts = noko_plugin::approval::read_receipts(
            &f.home.join(".noko/config.toml"),
            &noko_plugin::approval::ApprovalKind::Unsandboxed,
        )
        .unwrap();
        assert_eq!(receipts.len(), usize::from(value == "false"));
    }
    assert!(
        f.run(&server, &["plugin", "disable", "fixture"])
            .status
            .success()
    );
    assert_eq!(list()[0]["state"], "disabled");
    assert!(
        f.run(&server, &["plugin", "enable", "fixture"])
            .status
            .success()
    );
    assert_eq!(list()[0]["state"], "enabled");
    assert!(
        f.run(&server, &["plugin", "uninstall", "fixture"])
            .status
            .success()
    );
    assert_eq!(list(), json!([]));
}

#[tokio::test(flavor = "multi_thread")]
async fn trusted_home_symlink_is_resolved_before_store_walk() {
    use std::os::unix::fs::symlink;
    let server = MockServer::start().await;
    let mut f = Fixture::new("", false, false, true);
    f.config("");
    let alias = f.home.parent().unwrap().join("home-alias");
    symlink(&f.home, &alias).unwrap();
    f.home = alias;
    f.mocks(&server, 1, 1).await;
    let result = f.run(&server, &["plugin", "download", "fixture"]);
    assert!(result.status.success(), "{result:?}");
    f.clean_staging();
}

#[tokio::test(flavor = "multi_thread")]
async fn symlink_at_stage_is_rejected_before_archive_download() {
    use std::os::unix::fs::symlink;
    let server = MockServer::start().await;
    let f = Fixture::new("", false, false, true);
    f.config("");
    symlink(&f.work, f.home.join(".noko/plugin-staging")).unwrap();
    f.mocks(&server, 1, 0).await;
    let result = f.run(&server, &["plugin", "download", "fixture"]);
    assert_eq!(result.status.code(), Some(1), "{result:?}");
    assert!(String::from_utf8_lossy(&result.stderr).contains("symbolic link"));
    assert!(fs::read_dir(&f.work).unwrap().next().is_none());
}

#[tokio::test(flavor = "multi_thread")]
async fn dry_run_fetches_only_index_and_writes_nothing() {
    let server = MockServer::start().await;
    let f = Fixture::new("", false, false, true);
    f.config("");
    f.mocks(&server, 1, 0).await;
    let result = f.run(&server, &["plugin", "download", "fixture", "--dry-run"]);
    assert!(result.status.success(), "{result:?}");
    assert!(String::from_utf8_lossy(&result.stdout).starts_with("fixture\t1.0.0\tsha256:"));
    assert_eq!(fs::read_dir(f.home.join(".noko")).unwrap().count(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn invalid_signer_and_digest_fail_without_installation() {
    for (manifest_differs, bad_archive, trusted, archive_count) in [
        (false, false, false, 0),
        (true, false, true, 1),
        (false, true, true, 1),
    ] {
        let server = MockServer::start().await;
        let f = Fixture::new("", manifest_differs, bad_archive, trusted);
        f.config("");
        f.mocks(&server, 1, archive_count).await;
        let result = f.run(&server, &["plugin", "download", "fixture"]);
        assert_eq!(result.status.code(), Some(1), "{result:?}");
        f.clean_staging();
        let list = f.run(&server, &["plugin", "list"]);
        assert!(
            !String::from_utf8_lossy(&list.stdout).contains("fixture"),
            "{list:?}"
        );
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn offline_and_auto_install_disabled_do_not_fetch() {
    for (args, config) in [
        (vec!["plugin", "exec", "reader", "--offline"], ""),
        (
            vec!["plugin", "exec", "reader"],
            "\n[plugin.exec]\nauto_install=false\n",
        ),
    ] {
        let server = MockServer::start().await;
        let f = Fixture::new("", false, false, true);
        f.config(config);
        f.mocks(&server, 0, 0).await;
        let result = f.run(&server, &args);
        assert_eq!(result.status.code(), Some(2), "{result:?}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn whole_command_denial_prevents_fetch_and_subcommand_denial_prevents_archive() {
    for (rule, args, indexes) in [
        ("reader", vec!["plugin", "exec", "reader"], 0),
        (
            "reader digest",
            vec!["plugin", "exec", "reader", "--", "digest"],
            1,
        ),
    ] {
        let server = MockServer::start().await;
        let f = Fixture::new("", false, false, true);
        f.config(&format!("\n[plugin.exec]\ndenied_commands=['{rule}']\n"));
        f.mocks(&server, indexes, 0).await;
        let result = f.run(&server, &args);
        assert_eq!(result.status.code(), Some(1), "{result:?}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn implicit_rejects_host_scopes_and_startup_before_archive() {
    for extra in [
        "host_scopes=['read']",
        "[[startup]]\nname='service'\nexecutable='bin/run'",
    ] {
        let server = MockServer::start().await;
        let f = Fixture::new(extra, false, false, true);
        f.config("");
        f.mocks(&server, 1, 0).await;
        let result = f.run(&server, &["plugin", "exec", "reader"]);
        assert_eq!(result.status.code(), Some(1), "{result:?}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn unknown_command_and_project_catalog() {
    let server = MockServer::start().await;
    let f = Fixture::new("", false, false, true);
    f.config("");
    f.mocks(&server, 1, 0).await;
    let result = f.run(&server, &["plugin", "exec", "unknown"]);
    assert_eq!(result.status.code(), Some(2), "{result:?}");
    private_file(
        &f.work.join(".noko/config.toml"),
        "[plugin.catalog]\nregistry_id='project'\n",
    );
    let result = f.run(&server, &["plugin", "exec", "reader"]);
    assert_eq!(result.status.code(), Some(1), "{result:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn uninstall_suppresses_implicit_reacquisition() {
    let server = MockServer::start().await;
    let f = Fixture::new("", false, false, true);
    f.config("");
    f.mocks(&server, 2, 1).await;
    let download = f.run(&server, &["plugin", "download", "fixture"]);
    assert!(download.status.success(), "{download:?}");
    let uninstall = f.run(&server, &["plugin", "uninstall", "fixture"]);
    assert!(uninstall.status.success(), "{uninstall:?}");
    let exec = f.run(&server, &["plugin", "exec", "reader"]);
    assert_eq!(exec.status.code(), Some(1), "{exec:?}");
}

#[cfg(target_os = "macos")]
#[tokio::test(flavor = "multi_thread")]
async fn implicit_install_runs_and_second_exec_needs_no_network() {
    let server = MockServer::start().await;
    let f = Fixture::new("", false, false, true);
    f.config("");
    f.mocks(&server, 1, 1).await;
    for _ in 0..2 {
        let result = f.run(&server, &["plugin", "exec", "reader"]);
        assert_eq!(result.status.code(), Some(37), "{result:?}");
    }
}

#[cfg(target_os = "macos")]
#[tokio::test(flavor = "multi_thread")]
async fn stdin_and_stdout_are_forwarded() {
    use std::io::Write as _;
    use std::process::Stdio;
    let server = MockServer::start().await;
    let f = Fixture::new("", false, false, true);
    f.config("");
    f.mocks(&server, 1, 1).await;
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "exec", "cat"])
        .env("HOME", &f.home)
        .env(
            "NOKO_PLUGIN_REGISTRY_URL",
            format!("{}/index.json", server.uri()),
        )
        .current_dir(&f.work)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(b"abc").unwrap();
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success(), "{output:?}");
    assert_eq!(output.stdout, b"abc");
}

#[tokio::test(flavor = "multi_thread")]
async fn catalog_serial_rollback_is_rejected_before_archive() {
    let server = MockServer::start().await;
    let f = Fixture::new("", false, false, true);
    f.config("");
    private_file(
        &f.home.join(".noko/plugins/catalog-serials.json"),
        "{\"main\":2}",
    );
    f.mocks(&server, 1, 0).await;
    let result = f.run(&server, &["plugin", "download", "fixture"]);
    assert_eq!(result.status.code(), Some(1), "{result:?}");
    f.clean_staging();
}

#[cfg(target_os = "macos")]
#[tokio::test(flavor = "multi_thread")]
async fn action_implicitly_acquires_plugin() {
    let server = MockServer::start().await;
    let f = Fixture::new(
        "[[actions]]\nname='read'\nexecutable='bin/run'\nworkflow_ids=['noko/fixture-read']",
        false,
        false,
        true,
    );
    f.config("");
    f.mocks(&server, 1, 1).await;
    let result = f.run(&server, &["plugin", "action", "fixture", "read"]);
    assert_eq!(result.status.code(), Some(37), "{result:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn uninstall_reports_corrupt_suppression_file() {
    let server = MockServer::start().await;
    let f = Fixture::new("", false, false, true);
    f.config("");
    f.mocks(&server, 1, 1).await;
    assert!(
        f.run(&server, &["plugin", "download", "fixture"])
            .status
            .success()
    );
    private_file(
        &f.home.join(".noko/plugins/auto-install-suppressed.json"),
        "invalid json",
    );
    let result = f.run(&server, &["plugin", "uninstall", "fixture"]);
    assert!(result.status.success(), "{result:?}");
    assert!(
        String::from_utf8_lossy(&result.stderr)
            .contains("auto-install suppression could not be recorded"),
        "{result:?}"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn download_from_home_accepts_user_catalog() {
    let server = MockServer::start().await;
    let f = Fixture::new("", false, false, true);
    f.config("");
    f.mocks(&server, 1, 1).await;
    let result = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["plugin", "download", "fixture"])
        .env("HOME", &f.home)
        .env("NOKO_STATE_DIR", f.home.join("state"))
        .env(
            "NOKO_PLUGIN_REGISTRY_URL",
            format!("{}/index.json", server.uri()),
        )
        .current_dir(&f.home)
        .output()
        .unwrap();
    assert!(result.status.success(), "{result:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn official_action_fails_closed_without_provisioned_official_keys() {
    let server = MockServer::start().await;
    let mut f = Fixture::new(
        "[[actions]]\nname='read'\nexecutable='bin/run'\nworkflow_ids=['noko/fixture-read']",
        false,
        false,
        true,
    );
    f.index["registry"]["id"] = json!("default");
    f.index["packages"][0]["pluginRelease"]["registryId"] = json!("default");
    private_file(
        &f.home.join(".noko/config.toml"),
        "[plugin.catalog]\nregistry_id='default'\nurl='https://catalog.example/index.json'\nkeys=[]\n",
    );
    f.mocks(&server, 1, 0).await;
    let result = f.run(&server, &["plugin", "action", "fixture", "read"]);
    assert!(!result.status.success(), "{result:?}");
    assert!(
        !f.home
            .join(".noko/plugins/verified-releases/fixture.json")
            .exists()
    );
}
