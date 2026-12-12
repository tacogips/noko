//! Reusable isolated `XDG_CONFIG_HOME` + SQLite workflow DB environment for CLI integration tests (D39 §8).
#![forbid(unsafe_code)]
#![allow(dead_code)]

use std::{
    path::{Path, PathBuf},
    process::{Command, Output},
};

use tempfile::TempDir;

/// Per-test isolated `noko` environment backed by a private `TempDir` with `0700` directories
/// and a `0600` `<tmp>/xdg/noko/config.toml` configuring all `[paths]` inside `<tmp>/data/`.
pub struct IsolatedNokoEnv {
    _temp: TempDir,
    root: PathBuf,
    xdg_dir: PathBuf,
    home_dir: PathBuf,
    config_path: PathBuf,
    database_path: PathBuf,
    artifact_root: PathBuf,
    event_root: PathBuf,
    web_auth_root: PathBuf,
}

impl IsolatedNokoEnv {
    /// Create a fresh isolated environment with `0700` private dirs and `0600` `config.toml`.
    pub fn new() -> Self {
        let temp = tempfile::tempdir().expect("create isolated tempdir");
        let root = temp
            .path()
            .canonicalize()
            .expect("canonicalize isolated tempdir");
        let xdg_dir = root.join("xdg");
        let noko_cfg_dir = xdg_dir.join("noko");
        let home_dir = root.join("home");
        let data_dir = root.join("data");
        let db_dir = data_dir.join("db");
        let artifact_root = data_dir.join("artifacts");
        let event_root = data_dir.join("events");
        let web_auth_root = data_dir.join("web-auth");

        for dir in [
            &xdg_dir,
            &noko_cfg_dir,
            &home_dir,
            &data_dir,
            &db_dir,
            &artifact_root,
            &event_root,
            &web_auth_root,
        ] {
            std::fs::create_dir_all(dir).expect("create private dir");
            set_mode(dir, 0o700);
        }

        let database_path = db_dir.join("noko.sqlite");
        let config_path = noko_cfg_dir.join("config.toml");

        let env = Self {
            _temp: temp,
            root,
            xdg_dir,
            home_dir,
            config_path,
            database_path,
            artifact_root,
            event_root,
            web_auth_root,
        };
        env.set_config(&env.default_config_toml());
        env
    }

    /// Render the default `[paths]` TOML section pointing into this environment's private `<tmp>/data/`.
    #[must_use]
    pub fn default_config_toml(&self) -> String {
        format!(
            "[paths]\ndatabase = {:?}\nartifact_root = {:?}\nevent_root = {:?}\nweb_auth_root = {:?}\n",
            self.database_path.to_string_lossy().as_ref(),
            self.artifact_root.to_string_lossy().as_ref(),
            self.event_root.to_string_lossy().as_ref(),
            self.web_auth_root.to_string_lossy().as_ref(),
        )
    }

    /// Write `<tmp>/xdg/noko/config.toml` atomically with `0600` permissions.
    pub fn set_config(&self, toml_body: &str) {
        let parent = self.config_path.parent().expect("config parent");
        std::fs::create_dir_all(parent).expect("create config parent");
        set_mode(parent, 0o700);
        let tmp_path = parent.join(".config.toml.tmp");
        std::fs::write(&tmp_path, toml_body).expect("write temp config.toml");
        set_mode(&tmp_path, 0o600);
        std::fs::rename(&tmp_path, &self.config_path).expect("rename config.toml");
        set_mode(&self.config_path, 0o600);
    }

    /// Append extra TOML sections (such as `[plugin.catalog]`, `[tools]`, or `[sandbox.default_container]`)
    /// after the default `[paths]` block and write `config.toml` atomically with `0600` permissions.
    pub fn set_config_with_extra(&self, extra_toml: &str) {
        let mut body = self.default_config_toml();
        body.push('\n');
        body.push_str(extra_toml);
        self.set_config(&body);
    }

    /// Build a `Command` targeting the compiled `noko` binary with `XDG_CONFIG_HOME` and `HOME`
    /// isolated to this `TempDir` and all inherited `NOKO_*` env vars stripped.
    #[must_use]
    pub fn command(&self) -> Command {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_noko"));
        for (key, _) in std::env::vars_os() {
            if key
                .to_str()
                .is_some_and(|name| name.starts_with("NOKO_") || name == "RIELA_GIT_EXECUTABLE")
            {
                cmd.env_remove(key);
            }
        }
        cmd.env("XDG_CONFIG_HOME", &self.xdg_dir)
            .env("HOME", &self.home_dir)
            .current_dir(&self.root);
        cmd
    }

    /// Register a workflow file or bundle directory into the isolated SQLite DB via `noko workflow register`.
    pub fn register_workflow_path(&self, path: &Path) -> Output {
        let output = self
            .command()
            .args(["workflow", "register", "--overwrite"])
            .arg(path)
            .output()
            .expect("run noko workflow register");
        assert!(
            output.status.success(),
            "noko workflow register failed for {}:\nstdout: {}\nstderr: {}",
            path.display(),
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr),
        );
        output
    }

    /// Register a JSON workflow definition into the isolated SQLite DB via `noko workflow register --id <id>`.
    pub fn register_workflow_json(&self, id: &str, json: &str) -> Output {
        let scratch = self.root.join(format!(".seed-{id}.json"));
        std::fs::write(&scratch, json).expect("write workflow seed json");
        let output = self
            .command()
            .args(["workflow", "register", "--overwrite", "--id", id])
            .arg(&scratch)
            .output()
            .expect("run noko workflow register");
        let _ = std::fs::remove_file(&scratch);
        assert!(
            output.status.success(),
            "noko workflow register failed for id '{id}':\nstdout: {}\nstderr: {}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr),
        );
        output
    }

    /// Import all workflow files/bundles under `dir` into the isolated SQLite DB via `noko workflow import`.
    pub fn import_workflows(&self, dir: &Path) -> Output {
        let output = self
            .command()
            .args(["workflow", "import", "--overwrite"])
            .arg(dir)
            .output()
            .expect("run noko workflow import");
        assert!(
            output.status.success(),
            "noko workflow import failed for {}:\nstdout: {}\nstderr: {}",
            dir.display(),
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr),
        );
        output
    }

    #[must_use]
    pub fn root(&self) -> &Path {
        &self.root
    }

    #[must_use]
    pub fn database_path(&self) -> &Path {
        &self.database_path
    }

    #[must_use]
    pub fn artifact_root(&self) -> &Path {
        &self.artifact_root
    }

    #[must_use]
    pub fn event_root(&self) -> &Path {
        &self.event_root
    }

    #[must_use]
    pub fn web_auth_root(&self) -> &Path {
        &self.web_auth_root
    }

    #[must_use]
    pub fn config_path(&self) -> &Path {
        &self.config_path
    }

    #[must_use]
    pub fn home_dir(&self) -> &Path {
        &self.home_dir
    }

    #[must_use]
    pub fn xdg_dir(&self) -> &Path {
        &self.xdg_dir
    }
}

impl Default for IsolatedNokoEnv {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(unix)]
fn set_mode(path: &Path, mode: u32) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))
        .expect("set private permissions");
}

#[cfg(not(unix))]
fn set_mode(_path: &Path, _mode: u32) {}
