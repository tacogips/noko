#![cfg(unix)]
use std::{fs, os::unix::fs::PermissionsExt, path::Path, process::Command};

fn write_private(path: &Path, content: &str) {
    fs::write(path, content).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
}
fn fixture(dir: &Path, with_credentials: bool) {
    let root = dir.join("storage");
    fs::create_dir(&root).unwrap();
    let root = fs::canonicalize(root).unwrap();
    let inbound = dir.join("inbound.json");
    let pagination = dir.join("pagination.json");
    write_private(
        &inbound,
        r#"{"version":1,"records":[{"accessKeyId":"test","secretAccessKey":"synthetic-secret-value","principalId":"test"}]}"#,
    );
    write_private(
        &pagination,
        r#"{"version":1,"activeKeyId":"a","keys":{"a":"0000000000000000000000000000000000000000000000000000000000000000"}}"#,
    );
    let credentials = if with_credentials {
        serde_json::json!({"inboundFile":inbound,"paginationFile":pagination})
    } else {
        serde_json::json!({})
    };
    let config = serde_json::json!({
        "listener":{"bindAddr":"127.0.0.1:0","developmentPlaintext":true},
        "limits":{"maxHeaderBytes":8192,"maxObjectBytes":4096,"maxChunkBytes":1024,"maxInFlightBytes":8192,"maxConcurrentRequests":4,"maxXmlBytes":4096},
        "addressingStyles":["path"], "credentials": credentials,
        "backend":{"kind":"posix","rootDir":root,"layoutPolicy":"sharedLocalDirectory","durabilityMode":"relaxed"}
    });
    write_private(&dir.join("config.json"), &config.to_string());
}
fn command() -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_noko-s3"));
    command.env_clear();
    command
}
#[test]
fn help_and_invalid_arguments() {
    let help = command().arg("--help").output().unwrap();
    assert!(help.status.success());
    assert!(!String::from_utf8_lossy(&help.stdout).contains("gateway"));
    assert_eq!(command().arg("bad").status().unwrap().code(), Some(2));
    assert_eq!(command().arg("check").status().unwrap().code(), Some(2));
}

#[test]
fn version_has_no_gateway_wording() {
    let output = command().arg("--version").output().unwrap();
    assert_eq!(output.status.code(), Some(0));
    assert!(!output.stdout.is_empty());
    assert!(!String::from_utf8_lossy(&output.stdout).contains("gateway"));
    assert!(!String::from_utf8_lossy(&output.stderr).contains("gateway"));
}

#[test]
fn plugin_configuration_fails_closed() {
    let dir = tempfile::tempdir().unwrap();
    for config_dir in [None, Some(""), Some(dir.path().to_str().unwrap())] {
        let mut cmd = command();
        cmd.arg("check").env("NOKO_PLUGIN_ID", "s3");
        if let Some(config_dir) = config_dir {
            cmd.env("NOKO_PLUGIN_CONFIG_DIR", config_dir);
        }
        let output = cmd.output().unwrap();
        assert_eq!(output.status.code(), Some(1));
        assert!(output.stdout.is_empty());
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("configuration"),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}
#[test]
fn check_real_posix_and_plugin_policy() {
    let dir = tempfile::tempdir().unwrap();
    fixture(dir.path(), true);
    let output = command()
        .args(["check", "--config"])
        .arg(dir.path().join("config.json"))
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap(),
        serde_json::json!({"ok":true})
    );
    assert!(
        command()
            .arg("check")
            .env("NOKO_PLUGIN_ID", "s3")
            .env("NOKO_PLUGIN_CONFIG_DIR", dir.path())
            .status()
            .unwrap()
            .success()
    );
    assert_eq!(
        command()
            .args(["check", "serve"])
            .env("NOKO_PLUGIN_ID", "s3")
            .status()
            .unwrap()
            .code(),
        Some(2)
    );
    assert_eq!(
        command()
            .args(["check", "--config", "other"])
            .env("NOKO_PLUGIN_ID", "s3")
            .status()
            .unwrap()
            .code(),
        Some(2)
    );
}
#[test]
fn samba_check_reports_transport_unavailable() {
    let dir = tempfile::tempdir().unwrap();
    fixture(dir.path(), true);
    let config_path = dir.path().join("config.json");
    let mut config: serde_json::Value =
        serde_json::from_slice(&fs::read(&config_path).unwrap()).unwrap();
    config["backend"] = serde_json::json!({
        "kind": "samba", "server": "server", "share": "share", "rootPrefix": "root"
    });
    write_private(&config_path, &config.to_string());
    let output = command()
        .args(["check", "--config"])
        .arg(config_path)
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(!output.status.success());
    assert!(
        stderr.contains("SMB backend unavailable: no approved SMB2/3 client transport"),
        "{stderr}"
    );
    assert_ne!(stderr.trim(), "storage backend unavailable");
}

#[test]
fn missing_credentials_fail() {
    let dir = tempfile::tempdir().unwrap();
    fixture(dir.path(), false);
    let output = command()
        .args(["check", "--config"])
        .arg(dir.path().join("config.json"))
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("credentials"));
}

#[test]
fn manifest_pins_distinct_entry_points() {
    let manifest = include_str!("../../../crates/plugins/s3/noko-plugin.toml");
    let startup = manifest
        .split("[[startup]]")
        .nth(1)
        .unwrap()
        .split("[[")
        .next()
        .unwrap();
    let action = manifest
        .split("[[actions]]")
        .nth(1)
        .unwrap()
        .split("[[")
        .next()
        .unwrap();
    for section in [startup, action] {
        assert!(section.contains("executable = \"noko-s3\""));
        assert!(section.contains("host_scopes = []"));
    }
    assert!(startup.contains("args = [\"serve\"]"));
    assert!(action.contains("args = [\"check\"]"));
}

#[test]
fn standalone_and_host_serve_listen() {
    use std::{
        net::{TcpListener, TcpStream},
        thread,
        time::{Duration, Instant},
    };
    for host in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        fixture(dir.path(), true);
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let config_path = dir.path().join("config.json");
        let config = fs::read_to_string(&config_path)
            .unwrap()
            .replace("127.0.0.1:0", &address.to_string());
        write_private(&config_path, &config);
        drop(listener);
        let mut cmd = command();
        cmd.arg("serve");
        if host {
            cmd.env("NOKO_PLUGIN_ID", "s3")
                .env("NOKO_PLUGIN_CONFIG_DIR", dir.path());
        } else {
            cmd.arg("--config").arg(&config_path);
        }
        let mut child = cmd.spawn().unwrap();
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut ready = false;
        while Instant::now() < deadline {
            if TcpStream::connect(address).is_ok() {
                ready = true;
                break;
            }
            if child.try_wait().unwrap().is_some() {
                break;
            }
            thread::sleep(Duration::from_millis(20));
        }
        let _ = child.kill();
        child.wait().unwrap();
        assert!(ready, "server did not listen in host mode {host}");
    }
}
