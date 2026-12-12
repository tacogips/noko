#![cfg(unix)]
#![forbid(unsafe_code)]

#[path = "common/config_db.rs"]
mod config_db;

use std::{fs, os::unix::fs::PermissionsExt, path::PathBuf, process::Output};

struct Fixture {
    _root: tempfile::TempDir,
    env: config_db::IsolatedNokoEnv,
    home: PathBuf,
    work: PathBuf,
    source: PathBuf,
    binaries: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let base = root.path().canonicalize().unwrap();
        let env = config_db::IsolatedNokoEnv::new();
        let home = env.home_dir().to_path_buf();
        let work = base.join("work");
        let source = base.join("source");
        let binaries = base.join("binaries");
        for path in [&work, &source, &binaries] {
            fs::create_dir(path).unwrap();
        }
        fs::create_dir(home.join(".noko")).unwrap();
        fs::set_permissions(home.join(".noko"), fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(
            source.join("noko-plugin.toml"),
            "id='fixture'\nname='Fixture'\nversion='1.0.0'\n[[actions]]\nname='read'\nexecutable='noko-fixture-reader'\nworkflow_ids=['noko/fixture-read']\n[[commands]]\nname='reader'\nexecutable='noko-fixture-reader'\nflags=[]\n",
        )
        .unwrap();
        let binary = binaries.join("noko-fixture-reader");
        fs::write(&binary, "#!/bin/sh\nexit 37\n").unwrap();
        fs::set_permissions(binary, fs::Permissions::from_mode(0o700)).unwrap();
        Self {
            _root: root,
            env,
            home,
            work,
            source,
            binaries,
        }
    }

    fn config_path(&self) -> PathBuf {
        self.env.config_path().to_path_buf()
    }

    fn config(&self, text: &str, mode: u32) {
        let path = self.config_path();
        fs::write(&path, text).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
    }

    fn run(&self, args: &[&str]) -> Output {
        self.env
            .command()
            .args(args)
            .current_dir(&self.work)
            .output()
            .unwrap()
    }

    fn install(&self) -> Output {
        self.run(&["plugin", "install", self.source.to_str().unwrap()])
    }

    fn configure_binaries(&self) {
        let value = toml::Value::String(self.binaries.to_str().unwrap().to_owned());
        self.config(&format!("[plugin]\nbinary_directory = {value}\n"), 0o600);
    }
}

fn assert_success(output: &Output) {
    assert!(output.status.success(), "{output:?}");
}

fn assert_list_contains(home: &Fixture, expected: &str) {
    let result = home.run(&["plugin", "list"]);
    assert_success(&result);
    assert!(
        String::from_utf8_lossy(&result.stdout).contains(expected),
        "{result:?}"
    );
}

#[test]
fn installed_plugin_lifecycle_uses_approved_binary_directory() {
    let fixture = Fixture::new();
    fixture.configure_binaries();
    assert_success(&fixture.install());
    assert_list_contains(&fixture, "enabled");
    assert_success(&fixture.run(&["plugin", "disable", "fixture"]));
    assert_list_contains(&fixture, "disabled");
    assert_success(&fixture.run(&["plugin", "enable", "fixture"]));
    assert_list_contains(&fixture, "enabled");
    #[cfg(target_os = "macos")]
    {
        let result = fixture.run(&["plugin", "exec", "reader"]);
        assert_eq!(result.status.code(), Some(37), "{result:?}");
    }
    assert_success(&fixture.run(&["plugin", "uninstall", "fixture"]));
    let list = fixture.run(&["plugin", "list"]);
    assert_success(&list);
    assert!(
        !String::from_utf8_lossy(&list.stdout).contains("fixture"),
        "{list:?}"
    );
    assert!(fixture.source.exists());
}

#[test]
fn malformed_or_insecure_operator_config_fails_closed() {
    for case in ["malformed", "permissions", "hardlink"] {
        let fixture = Fixture::new();
        if case == "malformed" {
            fixture.config("[plugin\nbinary_directory = true\n", 0o600);
        } else {
            fixture.configure_binaries();
            if case == "permissions" {
                fs::set_permissions(fixture.config_path(), fs::Permissions::from_mode(0o644))
                    .unwrap();
            } else {
                fs::hard_link(fixture.config_path(), fixture.home.join("config-alias")).unwrap();
            }
        }
        let result = fixture.install();
        assert!(!result.status.success(), "{case}: {result:?}");
        let registry = fixture.home.join(".noko/plugins/registry.json");
        assert!(!registry.exists() || !fs::read_to_string(registry).unwrap().contains("fixture"));
    }
}
