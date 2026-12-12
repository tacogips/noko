#![forbid(unsafe_code)]

#[path = "common/config_db.rs"]
mod config_db;

use config_db::IsolatedNokoEnv;
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    process::Output,
};

fn run(env: &IsolatedNokoEnv, args: &[&str]) -> Output {
    env.command().args(args).output().unwrap()
}

fn code(output: &Output, expected: i32) {
    assert_eq!(
        output.status.code(),
        Some(expected),
        "stdout: {}\nstderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn d39_config_path_and_validate_reachable_on_invalid_file() {
    let env = IsolatedNokoEnv::new();
    for (content, mode) in [("[paths\n", 0o600), ("[paths]\n", 0o644)] {
        fs::write(env.config_path(), content).unwrap();
        fs::set_permissions(env.config_path(), fs::Permissions::from_mode(mode)).unwrap();
        code(&run(&env, &["config", "path"]), 0);
        let diagnostic = run(&env, &["config", "validate", "--output", "json"]);
        code(&diagnostic, 1);
        let report: serde_json::Value = serde_json::from_slice(&diagnostic.stdout).unwrap();
        assert_eq!(report["valid"], false);
        assert_eq!(report["path"], env.config_path().to_str().unwrap());
        assert_eq!(report["exists"], true);
        assert!(!report["errors"].as_array().unwrap().is_empty());
        code(&run(&env, &["workflow", "list"]), 2);
        code(&run(&env, &["run", "demo"]), 2);
        assert!(!env.database_path().exists());
        code(&run(&env, &["config", "init", "--force"]), 0);
        assert_eq!(
            fs::metadata(env.config_path())
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        code(&run(&env, &["config", "validate"]), 0);
    }
}

#[test]
fn d39_config_init_force_refuses_symlink() {
    let env = IsolatedNokoEnv::new();
    let target = env.root().join("target.toml");
    fs::write(&target, "sentinel").unwrap();
    fs::remove_file(env.config_path()).unwrap();
    symlink(&target, env.config_path()).unwrap();
    code(&run(&env, &["config", "init", "--force"]), 1);
    assert!(
        fs::symlink_metadata(env.config_path())
            .unwrap()
            .file_type()
            .is_symlink()
    );
    assert_eq!(fs::read_to_string(target).unwrap(), "sentinel");
}

#[test]
fn d39_config_locator_rejects_relative_xdg() {
    let env = IsolatedNokoEnv::new();
    for sub in ["path", "validate"] {
        let output = env
            .command()
            .env("XDG_CONFIG_HOME", "relative")
            .args(["config", sub])
            .output()
            .unwrap();
        code(&output, 2);
    }
    assert!(!env.home_dir().join(".config/noko/config.toml").exists());
}

#[test]
fn d39_config_set_and_show_effective() {
    let env = IsolatedNokoEnv::new();
    env.set_config_with_extra("[tools]\ngit_executable = \"/usr/bin/git\"\n");
    let new_db = env.root().join("data/db/changed.sqlite");
    code(
        &run(
            &env,
            &["config", "set", "paths.database", new_db.to_str().unwrap()],
        ),
        0,
    );
    let config = fs::read_to_string(env.config_path()).unwrap();
    assert!(config.contains("/usr/bin/git"));
    assert_eq!(
        fs::metadata(env.config_path())
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
    let output = run(&env, &["config", "show", "--effective"]);
    code(&output, 0);
    assert!(String::from_utf8_lossy(&output.stdout).contains(new_db.to_str().unwrap()));
    code(
        &run(&env, &["config", "set", "tools.git_executable", ""]),
        0,
    );
    assert!(
        !fs::read_to_string(env.config_path())
            .unwrap()
            .contains("/usr/bin/git")
    );
    for (key, value) in [("unknown.key", "value"), ("paths.database", "relative")] {
        code(&run(&env, &["config", "set", key, value]), 2);
    }
}

#[test]
fn d39_removed_cli_flags_rejected_with_exit_2() {
    let env = IsolatedNokoEnv::new();
    let commands: &[&[&str]] = &[
        &["run", "demo"],
        &["rrun", "demo"],
        &["node", "list"],
        &["call-step", "demo"],
        &["workflow-call", "demo"],
        &["events"],
        &["serve"],
        &["session", "list"],
        &["session", "prune"],
        &["session", "monitor"],
        &["task", "list"],
        &["gc"],
        &["graphql", "schema"],
        &["workflow", "list"],
        &["workflow", "register", "missing.json"],
        &["package", "run", "demo"],
    ];
    for args in commands {
        for flag in [
            "--session-store",
            "--artifact-root",
            "--workflow-definition-dir",
            "--event-root",
            "--runtime-environment-file",
            "--from-registry",
            "--mutable",
            "--exclude-mutable",
        ] {
            let mut command = env.command();
            command.args(*args).arg(flag);
            command.arg("unused");
            let output = command.output().unwrap();
            code(&output, 2);
            let diagnostic = format!(
                "{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            assert!(diagnostic.contains(flag), "{args:?}: {diagnostic}");
        }
    }
}

#[test]
fn d39_removed_env_vars_have_zero_effect() {
    let env = IsolatedNokoEnv::new();
    let git = env.root().join("configured-git");
    let marker = env.root().join("configured-git-called");
    fs::write(
        &git,
        format!("#!/bin/sh\ntouch {}\nexit 1\n", marker.display()),
    )
    .unwrap();
    fs::set_permissions(&git, fs::Permissions::from_mode(0o700)).unwrap();
    use std::io::Write;
    use std::net::TcpListener;
    use std::sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    };
    use std::time::Duration;

    let configured = TcpListener::bind("127.0.0.1:0").unwrap();
    let legacy = TcpListener::bind("127.0.0.1:0").unwrap();
    configured.set_nonblocking(true).unwrap();
    legacy.set_nonblocking(true).unwrap();
    let configured_url = format!("http://{}/index.json", configured.local_addr().unwrap());
    let legacy_url = format!("http://{}/index.json", legacy.local_addr().unwrap());
    let stop = Arc::new(AtomicBool::new(false));
    let hit = Arc::new(AtomicBool::new(false));
    let server_stop = Arc::clone(&stop);
    let server_hit = Arc::clone(&hit);
    let server = std::thread::spawn(move || {
        while !server_stop.load(Ordering::SeqCst) {
            match configured.accept() {
                Ok((mut stream, _)) => {
                    server_hit.store(true, Ordering::SeqCst);
                    let _ = stream.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                }
                Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(10))
                }
                Err(err) => panic!("catalog listener: {err}"),
            }
        }
    });
    let bin = env.root().join("bin");
    fs::create_dir(&bin).unwrap();
    fs::set_permissions(&bin, fs::Permissions::from_mode(0o700)).unwrap();
    let docker = bin.join("docker");
    fs::write(&docker, "#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&docker, fs::Permissions::from_mode(0o700)).unwrap();
    #[cfg(target_os = "macos")]
    let voice = {
        let path = env.root().join("voice-helper");
        let body = "#!/bin/sh\nprintf '%s\\n' '[{\"uid\":\"cfg-mic\",\"name\":\"Configured\",\"default\":true}]'\n";
        fs::write(&path, body).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        let digest = ring::digest::digest(&ring::digest::SHA256, body.as_bytes());
        let hex: String = digest
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let checksum = env.root().join("voice-helper.sha256");
        fs::write(&checksum, hex).unwrap();
        fs::set_permissions(&checksum, fs::Permissions::from_mode(0o600)).unwrap();
        path
    };
    #[cfg(not(target_os = "macos"))]
    let voice = std::path::PathBuf::from("/usr/bin/true");
    env.set_config_with_extra(&format!("[tools]\ngit_executable = {:?}\nvoice_helper_path = {:?}\n[plugin.catalog]\nregistry_id = \"default\"\nurl = {:?}\nkeys = []\n[sandbox.default_container]\nruntime = \"docker\"\nimage = \"configured:1\"\n", git.to_str().unwrap(), voice.to_str().unwrap(), configured_url));
    let legacy_root = env.root().join("legacy-auth");
    let legacy_root_text = legacy_root.to_str().unwrap();
    let vars = [
        ("NOKO_WEB_AUTH_ROOT", legacy_root_text),
        ("NOKO_PLUGIN_REGISTRY_URL", legacy_url.as_str()),
        ("NOKO_GIT_EXECUTABLE", "/nonexistent/legacy-git"),
        ("RIELA_GIT_EXECUTABLE", "/nonexistent/legacy-riela-git"),
        ("NOKO_VOICE_HELPER_PATH", "/nonexistent/legacy-voice"),
        ("NOKO_DEFAULT_CONTAINER_PROFILE", "legacy"),
        ("NOKO_DEFAULT_CONTAINER_RUNTIME", "podman"),
        ("NOKO_DEFAULT_CONTAINER_IMAGE", "legacy:1"),
    ];
    let baseline = run(&env, &["config", "show", "--effective", "--output", "json"]);
    code(&baseline, 0);
    let overridden = env
        .command()
        .envs(vars)
        .args(["config", "show", "--effective", "--output", "json"])
        .output()
        .unwrap();
    code(&overridden, 0);
    let baseline: serde_json::Value = serde_json::from_slice(&baseline.stdout).unwrap();
    let overridden: serde_json::Value = serde_json::from_slice(&overridden.stdout).unwrap();
    assert_eq!(baseline, overridden);
    let plugin = env
        .command()
        .envs(vars)
        .args(["plugin", "download", "fixture", "--dry-run"])
        .output()
        .unwrap();
    stop.store(true, Ordering::SeqCst);
    server.join().unwrap();
    assert!(
        hit.load(Ordering::SeqCst),
        "configured catalog was not contacted: {}",
        String::from_utf8_lossy(&plugin.stderr)
    );
    assert!(
        matches!(legacy.accept(), Err(err) if err.kind() == std::io::ErrorKind::WouldBlock),
        "legacy catalog was contacted"
    );
    #[cfg(target_os = "macos")]
    {
        let output = env
            .command()
            .envs(vars)
            .args(["voice", "devices"])
            .output()
            .unwrap();
        code(&output, 0);
        assert!(String::from_utf8_lossy(&output.stdout).contains("cfg-mic"));
    }
    #[cfg(not(target_os = "macos"))]
    {
        let plain = run(&env, &["voice", "devices"]);
        let changed = env
            .command()
            .envs(vars)
            .args(["voice", "devices"])
            .output()
            .unwrap();
        assert_eq!(plain.status.code(), changed.status.code());
        assert_eq!(plain.stdout, changed.stdout);
        assert_eq!(plain.stderr, changed.stderr);
    }
    let sandbox = env
        .command()
        .envs(vars)
        .env("PATH", &bin)
        .args([
            "sandbox",
            "container",
            "show",
            "--resolve",
            "--output",
            "json",
        ])
        .output()
        .unwrap();
    code(&sandbox, 0);
    let sandbox: serde_json::Value = serde_json::from_slice(&sandbox.stdout).unwrap();
    assert_eq!(sandbox["runtime"], "docker");
    assert_eq!(sandbox["image"], "configured:1");
    let checkout = env
        .command()
        .envs(vars)
        .args(["package", "checkout", "https://github.com/example/fixture"])
        .output()
        .unwrap();
    assert!(!checkout.status.success());
    assert!(
        marker.exists(),
        "package checkout did not invoke the configured git executable"
    );
    let invite = env
        .command()
        .envs(vars)
        .env("NOKO_WEB_ORIGIN", "http://localhost:8787")
        .args(["auth", "invite", "alice"])
        .output()
        .unwrap();
    code(&invite, 0);
    assert!(!legacy_root.exists());
    assert!(env.web_auth_root().join("credentials.json").is_file());
    assert!(!env.web_auth_root().join(".noko").exists());
    assert!(!env.home_dir().join(".noko/web-auth").exists());
}
