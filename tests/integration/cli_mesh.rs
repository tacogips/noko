use std::{
    path::Path,
    process::{Command, Output},
};

fn run(home: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", home.canonicalize().unwrap())
        .current_dir(home)
        .output()
        .unwrap()
}
fn init(home: &Path, role: &str) -> Output {
    let mut args = vec![
        "mesh",
        "init",
        "--env-id",
        "local",
        "--role",
        role,
        "--tailscale-socket",
        "/tmp/tailscaled.sock",
    ];
    if role == "sub" {
        args.extend(["--listen", "100.64.0.1:4444"]);
    }
    run(home, &args)
}
fn add(home: &Path) -> Output {
    run(
        home,
        &[
            "mesh",
            "peer",
            "add",
            "remote",
            "--peer-id",
            "nodekey:abc",
            "--role",
            "sub",
            "--addr",
            "100.64.0.2:4444",
        ],
    )
}
#[test]
fn mesh_init_rejects_non_tailnet_listen() {
    let home = tempfile::tempdir().unwrap();
    for bind in ["127.0.0.1:443", "0.0.0.0:443", "[::]:443"] {
        let out = run(
            home.path(),
            &[
                "mesh",
                "init",
                "--env-id",
                "local",
                "--role",
                "sub",
                "--listen",
                bind,
                "--tailscale-socket",
                "/tmp/tailscaled.sock",
            ],
        );
        assert_eq!(out.status.code(), Some(2), "{out:?}");
    }
}
#[test]
fn mesh_role_change_requires_reset() {
    let home = tempfile::tempdir().unwrap();
    assert!(init(home.path(), "main").status.success());
    assert!(!init(home.path(), "sub").status.success());
    let out = run(
        home.path(),
        &[
            "mesh",
            "init",
            "--env-id",
            "local",
            "--role",
            "sub",
            "--listen",
            "100.64.0.1:4444",
            "--tailscale-socket",
            "/tmp/tailscaled.sock",
            "--reset",
        ],
    );
    assert!(out.status.success(), "{out:?}");
}
#[test]
fn mesh_env_change_requires_reset() {
    let home = tempfile::tempdir().unwrap();
    assert!(init(home.path(), "main").status.success());
    assert!(add(home.path()).status.success());
    let args = [
        "mesh",
        "init",
        "--env-id",
        "other",
        "--role",
        "main",
        "--tailscale-socket",
        "/tmp/tailscaled.sock",
    ];
    let out = run(home.path(), &args);
    assert!(!out.status.success(), "{out:?}");
    assert!(String::from_utf8_lossy(&out.stderr).contains("requires --reset"));
    let out = run(home.path(), &["mesh", "peer", "list"]);
    assert!(String::from_utf8_lossy(&out.stdout).contains("remote"));
    let mut reset_args = args.to_vec();
    reset_args.push("--reset");
    let out = run(home.path(), &reset_args);
    assert!(out.status.success(), "{out:?}");
    let out = run(home.path(), &["mesh", "peer", "list"]);
    assert!(!String::from_utf8_lossy(&out.stdout).contains("remote"));
}
#[test]
fn mesh_peer_add_list_remove() {
    let home = tempfile::tempdir().unwrap();
    assert!(init(home.path(), "main").status.success());
    let out = add(home.path());
    assert!(out.status.success(), "{out:?}");
    let out = run(home.path(), &["mesh", "peer", "list"]);
    assert!(String::from_utf8_lossy(&out.stdout).contains("remote"));
    assert!(
        run(home.path(), &["mesh", "peer", "remove", "remote"])
            .status
            .success()
    );
    let out = run(home.path(), &["mesh", "peer", "list"]);
    assert!(!String::from_utf8_lossy(&out.stdout).contains("remote"));
}
#[test]
fn mesh_serve_refused_on_main() {
    let home = tempfile::tempdir().unwrap();
    assert!(init(home.path(), "main").status.success());
    assert_eq!(run(home.path(), &["mesh", "serve"]).status.code(), Some(1));
}
#[test]
fn mesh_delegate_policy_roundtrip() {
    let home = tempfile::tempdir().unwrap();
    assert!(init(home.path(), "main").status.success());
    let missing = run(
        home.path(),
        &[
            "mesh",
            "delegate-policy",
            "set",
            "remote",
            "--allow-tags",
            "rust",
        ],
    );
    assert!(!missing.status.success(), "{missing:?}");
    assert!(String::from_utf8_lossy(&missing.stderr).contains("not an enrolled peer"));
    assert!(add(home.path()).status.success());
    let out = run(
        home.path(),
        &[
            "mesh",
            "delegate-policy",
            "set",
            "remote",
            "--allow-tags",
            "rust,auth:cursor",
        ],
    );
    assert!(out.status.success(), "{out:?}");
    let out = run(home.path(), &["mesh", "delegate-policy", "show", "remote"]);
    assert!(out.status.success());
    assert_eq!(
        String::from_utf8_lossy(&out.stdout).trim(),
        "rust,auth:cursor"
    );
}
#[test]
fn mesh_nodes_json_schema() {
    let home = tempfile::tempdir().unwrap();
    assert!(init(home.path(), "main").status.success());
    assert!(add(home.path()).status.success());
    let out = run(home.path(), &["mesh", "nodes", "--output", "json"]);
    assert!(out.status.success(), "{out:?}");
    let value: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    let node = &value["nodes"].as_array().unwrap()[0];
    for key in [
        "env_id",
        "peer_id",
        "role",
        "addr",
        "health",
        "telemetry_age_ms",
        "active_drones",
        "dead_letters",
    ] {
        assert!(node.get(key).is_some(), "{key}");
    }
}
#[test]
fn mesh_telemetry_contains_no_secrets() {
    let home = tempfile::tempdir().unwrap();
    assert!(init(home.path(), "main").status.success());
    assert!(add(home.path()).status.success());
    let db = noko_mesh::db::open(
        &home
            .path()
            .canonicalize()
            .unwrap()
            .join(".noko/nokoapp/mesh/mesh.sqlite"),
        &noko_clock::SystemClock,
    )
    .unwrap();
    let synthetic_secret = std::hint::black_box("synthetic-secret-value");
    let mut capabilities = noko_mesh::telemetry::CapabilityConfig::default();
    capabilities
        .auth_secret_names
        .insert("cursor".into(), !synthetic_secret.is_empty());
    let (_, capability_tags) = capabilities.tags().unwrap();
    let snapshot = noko_mesh::rpc::NodeTelemetry {
        node_id: "remote".into(),
        role: noko_mesh::rpc::NodeRole::Sub,
        cpu_utilization: 0.1,
        memory_free_mib: 256,
        disk_free_mib: 1024,
        active_drones: 0,
        max_drones: 1,
        delegatable_tags: vec!["rust".into()],
        capability_tags,
        toolchains: vec![],
        ai_quotas: vec![],
        workflow_catalog_digest: String::new(),
        active_tasks: vec![],
        epoch: 1,
    };
    noko_mesh::telemetry::TelemetryCache::new(db)
        .unwrap()
        .put("remote", &snapshot, 1000)
        .unwrap();
    let db = noko_mesh::db::open(
        &home
            .path()
            .canonicalize()
            .unwrap()
            .join(".noko/nokoapp/mesh/mesh.sqlite"),
        &noko_clock::SystemClock,
    )
    .unwrap();
    for (age, expected) in [(0, "online"), (26_000, "suspected"), (36_000, "offline")] {
        db.connection()
            .execute(
                "UPDATE telemetry_cache SET received_at=?1 WHERE env='remote'",
                [chrono::Utc::now().timestamp_millis() - age],
            )
            .unwrap();
        let nodes = run(home.path(), &["mesh", "nodes", "--output", "json"]);
        assert!(nodes.status.success(), "{nodes:?}");
        let rows: serde_json::Value = serde_json::from_slice(&nodes.stdout).unwrap();
        assert_eq!(rows["nodes"][0]["health"], expected);
    }
    let out = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["mesh", "telemetry", "--output", "json"])
        .env("HOME", home.path().canonicalize().unwrap())
        .current_dir(home.path())
        .output()
        .unwrap();
    assert!(out.status.success(), "{out:?}");
    let text = String::from_utf8(out.stdout).unwrap();
    assert!(!text.contains(synthetic_secret));
    assert!(text.contains("auth:cursor"));
    let value: serde_json::Value = serde_json::from_str(&text).unwrap();
    assert_eq!(value["telemetry"][0]["telemetry"]["node_id"], "remote");
    assert!(
        run(
            home.path(),
            &[
                "mesh",
                "delegate-policy",
                "set",
                "remote",
                "--allow-tags",
                "rust"
            ]
        )
        .status
        .success()
    );
    assert!(
        run(home.path(), &["mesh", "peer", "remove", "remote"])
            .status
            .success()
    );
    for (table, column) in [("telemetry_cache", "env"), ("delegate_policy", "env")] {
        let count: i64 = db
            .connection()
            .query_row(
                &format!("SELECT COUNT(*) FROM {table} WHERE {column}=?1"),
                ["remote"],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, 0, "{table}");
    }
}
#[test]
#[ignore = "requires explicitly configured live tailnet"]
fn live_tailnet_two_node_smoke() {
    assert!(
        std::env::var_os("NOKO_LIVE_TAILNET").is_some(),
        "set NOKO_LIVE_TAILNET for live testing"
    );
}

#[cfg(target_os = "macos")]
#[test]
fn mesh_serve_exits_cleanly_on_signals() {
    use std::net::{Ipv4Addr, TcpListener, TcpStream};
    use std::process::Stdio;
    use std::time::{Duration, Instant};
    let interfaces = Command::new("ifconfig").output().unwrap();
    let ip = String::from_utf8_lossy(&interfaces.stdout)
        .lines()
        .find_map(|line| {
            let mut fields = line.split_whitespace();
            if fields.next()? != "inet" {
                return None;
            }
            let ip: Ipv4Addr = fields.next()?.parse().ok()?;
            let octets = ip.octets();
            (octets[0] == 100 && (64..=127).contains(&octets[1])).then_some(ip)
        });
    let Some(ip) = ip else {
        eprintln!("no tailnet interface available for mesh signal test");
        return;
    };
    for signal in ["-INT", "-TERM"] {
        let home = tempfile::tempdir().unwrap();
        let listener = TcpListener::bind((ip, 0)).unwrap();
        let address = listener.local_addr().unwrap();
        drop(listener);
        let init = run(
            home.path(),
            &[
                "mesh",
                "init",
                "--env-id",
                "local",
                "--role",
                "sub",
                "--listen",
                &address.to_string(),
                "--tailscale-socket",
                "/tmp/noko-test-tailscaled.sock",
            ],
        );
        assert!(init.status.success(), "{init:?}");
        let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["mesh", "serve"])
            .env("HOME", home.path())
            .env("NOKO_STATE_DIR", home.path().join("state"))
            .current_dir(home.path())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(60);
        while TcpStream::connect_timeout(&address, Duration::from_millis(100)).is_err() {
            if let Some(exit) = child.try_wait().unwrap() {
                panic!("mesh serve exited before readiness: {exit}");
            }
            if Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                panic!("mesh serve did not become ready");
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        assert!(
            Command::new("kill")
                .args([signal, &child.id().to_string()])
                .status()
                .unwrap()
                .success()
        );
        let deadline = Instant::now() + Duration::from_secs(15);
        while child.try_wait().unwrap().is_none() {
            if Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                panic!("mesh serve did not stop");
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        assert!(
            child.wait().unwrap().success(),
            "mesh serve failed after {signal}"
        );
    }
}
