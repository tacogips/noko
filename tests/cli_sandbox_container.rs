#![forbid(unsafe_code)]
#![cfg(unix)]

mod common;
use common::config_db::IsolatedNokoEnv;
use std::{os::unix::fs::PermissionsExt, path::PathBuf, process::Output};
struct Fixture {
    home: IsolatedNokoEnv,
    home_path: PathBuf,
}
impl Fixture {
    fn new() -> Self {
        let home = IsolatedNokoEnv::new();
        let home_path = home.home_dir().to_path_buf();
        let bin = home_path.join("bin");
        std::fs::create_dir(&bin).unwrap();
        // Offline engine fixtures report the synthetic images as locally available.
        // These CLI registry tests never execute a container.
        for name in ["podman", "docker"] {
            let path = bin.join(name);
            std::fs::write(&path, "#!/bin/sh\nexit 0\n").unwrap();
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        Self { home, home_path }
    }
    fn run(&self, args: &[&str], env: &[(&str, &str)]) -> Output {
        let original = std::fs::read_to_string(self.home.config_path()).unwrap();
        if !env.is_empty() {
            let mut config = original.clone();
            config.push_str("\n[sandbox.default_container]\n");
            for (key, value) in env {
                let name = match *key {
                    "NOKO_DEFAULT_CONTAINER_RUNTIME" => "runtime",
                    "NOKO_DEFAULT_CONTAINER_IMAGE" => "image",
                    "NOKO_DEFAULT_CONTAINER_PROFILE" => "profile",
                    _ => panic!("unknown container setting: {key}"),
                };
                config.push_str(&format!("{name} = {value:?}\n"));
            }
            self.home.set_config(&config);
        }
        let output = self
            .home
            .command()
            .args(args)
            .env("PATH", self.home_path.join("bin"))
            .output()
            .unwrap();
        if !env.is_empty() {
            self.home.set_config(&original);
        }
        output
    }
    fn register(&self) {
        let output = self.run(
            &[
                "sandbox",
                "container",
                "register",
                "demo",
                "--runtime",
                "podman",
                "--image",
                "example:1",
            ],
            &[],
        );
        assert_status(&output, 0);
    }
}
fn assert_status(output: &Output, code: i32) {
    assert_eq!(
        output.status.code(),
        Some(code),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}
fn stderr(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}
#[test]
fn container_register_list_show() {
    let f = Fixture::new();
    f.register();
    for op in [
        &["sandbox", "container", "list", "--output", "json"][..],
        &["sandbox", "container", "show", "demo", "--output", "json"][..],
    ] {
        let o = f.run(op, &[]);
        assert_status(&o, 0);
        assert!(String::from_utf8_lossy(&o.stdout).contains("example:1"));
        if op[2] == "list" {
            let envelope: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
            assert!(
                envelope["containers"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|row| row.to_string().contains("example:1"))
            );
        }
    }
}
#[test]
fn container_register_requires_replace() {
    let f = Fixture::new();
    f.register();
    let args = [
        "sandbox",
        "container",
        "register",
        "demo",
        "--runtime",
        "docker",
        "--image",
        "example:2",
    ];
    let duplicate = f.run(&args, &[]);
    assert_status(&duplicate, 1);
    assert!(!stderr(&duplicate).is_empty());
    let mut replace = args.to_vec();
    replace.push("--replace");
    assert_status(&f.run(&replace, &[]), 0);
    let shown = f.run(
        &["sandbox", "container", "show", "demo", "--output", "json"],
        &[],
    );
    assert_status(&shown, 0);
    let shown = String::from_utf8_lossy(&shown.stdout);
    assert!(
        shown.contains("docker") && shown.contains("example:2"),
        "{shown}"
    );
}
#[test]
fn container_remove_default_requires_force() {
    let f = Fixture::new();
    f.register();
    assert_status(&f.run(&["sandbox", "container", "default", "demo"], &[]), 0);
    let rejected = f.run(&["sandbox", "container", "remove", "demo"], &[]);
    assert_status(&rejected, 1);
    assert!(!stderr(&rejected).is_empty());
    assert_status(
        &f.run(&["sandbox", "container", "remove", "demo", "--force"], &[]),
        0,
    );
}
#[test]
fn container_default_profile_and_runtime() {
    let f = Fixture::new();
    f.register();
    assert_status(&f.run(&["sandbox", "container", "default", "demo"], &[]), 0);
    let shown = f.run(&["sandbox", "container", "show", "--default"], &[]);
    assert_status(&shown, 0);
    assert!(String::from_utf8_lossy(&shown.stdout).contains("demo"));
    assert_status(
        &f.run(
            &[
                "sandbox",
                "container",
                "default",
                "--runtime",
                "docker",
                "--image",
                "example:2",
            ],
            &[],
        ),
        0,
    );
    let o = f.run(&["sandbox", "container", "show", "--default"], &[]);
    assert_status(&o, 0);
    assert!(String::from_utf8_lossy(&o.stdout).contains("example:2"));
    assert_status(
        &f.run(&["sandbox", "container", "default", "--clear"], &[]),
        0,
    );
    let cleared = f.run(&["sandbox", "container", "show", "--default"], &[]);
    assert_status(&cleared, 1);
    assert!(stderr(&cleared).contains("no default container"));
}
#[test]
fn container_show_resolve_env_override() {
    let f = Fixture::new();
    f.register();
    assert_status(&f.run(&["sandbox", "container", "default", "demo"], &[]), 0);
    let o = f.run(
        &["sandbox", "container", "show", "--resolve"],
        &[("NOKO_DEFAULT_CONTAINER_IMAGE", "example:override")],
    );
    assert_status(&o, 0);
    assert!(String::from_utf8_lossy(&o.stdout).contains("example:override"));
}
#[test]
fn container_show_resolve_unavailable_exit_125() {
    let f = Fixture::new();
    let o = f.run(&["sandbox", "container", "show", "--resolve"], &[]);
    assert_status(&o, 125);
    assert!(stderr(&o).contains("no default container is configured"));
    assert!(!stderr(&o).to_lowercase().contains("host execution"));
}
#[test]
fn container_show_resolve_missing_local_image() {
    let f = Fixture::new();
    f.register();
    let runner = f.home_path.join("bin/podman");
    std::fs::write(&runner, "#!/bin/sh\nexit 1\n").unwrap();
    let output = f.run(&["sandbox", "container", "show", "demo", "--resolve"], &[]);
    assert_status(&output, 125);
    assert!(
        stderr(&output).contains("image is unavailable"),
        "{}",
        stderr(&output)
    );
}
#[test]
fn container_rejects_relative_runner_path() {
    let f = Fixture::new();
    let o = f.run(
        &[
            "sandbox",
            "container",
            "register",
            "demo",
            "--runtime",
            "podman",
            "--image",
            "example:1",
            "--runner-path",
            "bin/podman",
        ],
        &[],
    );
    assert_status(&o, 2);
    assert!(stderr(&o).contains("runner path must be absolute"));
}
#[test]
fn setup_container_dry_run_executes_nothing() {
    let f = Fixture::new();
    let o = f.run(&["setup", "container", "--dry-run"], &[]);
    assert_status(&o, 0);
    assert!(String::from_utf8_lossy(&o.stdout).contains("Install"));
    assert!(!f.home.home_dir().join(".noko").exists());
}
#[test]
fn setup_container_print_script_stdout() {
    let f = Fixture::new();
    let o = f.run(&["setup", "container", "--print-script"], &[]);
    assert_status(&o, 0);
    assert!(!o.stdout.is_empty());
    assert!(o.stderr.is_empty());
}

#[test]
fn container_show_resolve_apple_not_admitted() {
    let f = Fixture::new();
    let registered = f.run(
        &[
            "sandbox",
            "container",
            "register",
            "apple",
            "--runtime",
            "apple-container",
            "--image",
            "example:1",
        ],
        &[],
    );
    assert_status(&registered, 0);
    let resolved = f.run(&["sandbox", "container", "show", "apple", "--resolve"], &[]);
    assert_status(&resolved, 125);
    assert!(
        stderr(&resolved).contains("not admitted"),
        "{}",
        stderr(&resolved)
    );
}

#[test]
fn container_resolve_profile_and_runtime_overrides() {
    let f = Fixture::new();
    f.register();
    let register = f.run(
        &[
            "sandbox",
            "container",
            "register",
            "other",
            "--runtime",
            "docker",
            "--image",
            "other:1",
        ],
        &[],
    );
    assert_status(&register, 0);
    let profile = f.run(
        &["sandbox", "container", "show", "--resolve"],
        &[("NOKO_DEFAULT_CONTAINER_PROFILE", "other")],
    );
    assert_status(&profile, 0);
    assert!(String::from_utf8_lossy(&profile.stdout).contains("other:1"));
    let runtime = f.run(
        &["sandbox", "container", "show", "--resolve"],
        &[
            ("NOKO_DEFAULT_CONTAINER_RUNTIME", "docker"),
            ("NOKO_DEFAULT_CONTAINER_IMAGE", "override:1"),
        ],
    );
    assert_status(&runtime, 0);
    let stdout = String::from_utf8_lossy(&runtime.stdout);
    assert!(
        stdout.contains("docker") && stdout.contains("override:1"),
        "{stdout}"
    );
    let removed = f.run(&["sandbox", "container", "remove", "other"], &[]);
    assert_status(&removed, 0);
    let shown = f.run(&["sandbox", "container", "show", "other"], &[]);
    assert_status(&shown, 1);
    assert!(stderr(&shown).contains("unavailable"));
}
