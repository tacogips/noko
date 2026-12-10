use super::*;
use noko_pkg::archive::{ArchiveMethod, pack_package_archive};
use ring::{
    digest,
    rand::SystemRandom,
    signature::{Ed25519KeyPair, KeyPair},
};
use std::{fs, os::unix::fs::PermissionsExt, path::Path};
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
    index: serde_json::Value,
    archive: Vec<u8>,
    key: String,
}
impl Fixture {
    fn new(extra: &str, archive_manifest_differs: bool, bad_archive: bool, trusted: bool) -> Self {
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
            index,
            archive,
            key,
        }
    }
    fn config(&self, server: &MockServer) {
        private_file(
            &self.home.join(".noko/config.toml"),
            &format!(
                "[plugin.catalog]\nregistry_id='main'\nurl='{}/index.json'\nkeys=['ed25519:{}']\n",
                server.uri(),
                self.key
            ),
        );
    }
}

#[tokio::test]
async fn tui_install_verifies_catalog_archive_digest() {
    for bad in [false, true] {
        let server = MockServer::start().await;
        let f = Fixture::new("", false, bad, true);
        f.config(&server);
        let config = f.home.join(".noko/config.toml");
        let original = fs::read_to_string(&config).unwrap();
        fs::write(
            &config,
            original.replace(&server.uri(), "http://127.0.0.1:1"),
        )
        .unwrap();
        Mock::given(method("GET"))
            .and(path("/index.json"))
            .respond_with(ResponseTemplate::new(200).set_body_json(&f.index))
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/archives/fixture-1.0.0.nokopkg"))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(f.archive.clone()))
            .mount(&server)
            .await;
        let app = f.home.join(".noko/app");
        fs::create_dir_all(&app).unwrap();
        let env = noko_sandbox::EnvMap::from([(
            "NOKO_PLUGIN_REGISTRY_URL".into(),
            format!("{}/index.json", server.uri()),
        )]);
        let result = dispatch(
            &app,
            "tui.plugin",
            &json!({"Install": {"id": "fixture"}}),
            &env,
            None,
        )
        .await;
        if bad {
            assert!(result.is_err(), "changed archive must be refused");
        } else {
            assert!(result.is_ok(), "catalog installation failed: {result:?}");
        }
    }
}
