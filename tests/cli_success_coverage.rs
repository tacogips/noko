use std::{
    fs,
    path::Path,
    process::{Command, Output},
};

fn run(root: &Path, args: &[&str]) -> Output {
    let output = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", root)
        .env("NOKO_STATE_DIR", root.join("state"))
        .current_dir(root)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    output
}

#[test]
fn hook_vendors_record_success() {
    for vendor in ["claude", "codex", "cursor"] {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().canonicalize().unwrap();
        let output = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["hook", vendor, "--dry-run"])
            .env("HOME", &root)
            .env("NOKO_STATE_DIR", root.join("state"))
            .env("NOKO_HOOK_RECORDING", "required")
            .env("NOKO_WORKFLOW_ID", "workflow")
            .env("NOKO_WORKFLOW_EXECUTION_ID", "execution")
            .env("NOKO_NODE_ID", "node")
            .env("NOKO_NODE_EXEC_ID", "node-execution")
            .current_dir(&root)
            .output()
            .unwrap();
        assert!(output.status.success(), "{vendor}: {output:?}");
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(value["command"], vendor);
        assert_eq!(value["status"], "ok");
        assert_eq!(value["records"][0], format!("vendor={vendor}"));
        let capture = fs::read_to_string(root.join(".noko/nokoapp/hooks/captures.jsonl")).unwrap();
        let capture: serde_json::Value = serde_json::from_str(&capture).unwrap();
        assert_eq!(capture["vendor"], vendor);
        assert_eq!(capture["context"]["workflow_id"], "workflow");
    }
}

#[test]
fn plugin_config_allow_set_auto_install_show() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    run(&root, &["plugin", "config", "deny", "writer"]);
    assert!(
        String::from_utf8_lossy(&run(&root, &["plugin", "config", "show"]).stdout)
            .contains("writer")
    );
    run(&root, &["plugin", "config", "allow", "writer"]);
    run(&root, &["plugin", "config", "set-auto-install", "off"]);
    let show = run(&root, &["plugin", "config", "show"]);
    let shown = String::from_utf8_lossy(&show.stdout);
    assert!(!shown.contains("writer"));
    assert!(shown.contains("auto_install = false"));
}

#[test]
fn plugin_link_config_dir_log_unlink() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let source = root.join("fixture");
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("noko-plugin.toml"),
        "id='fixture'\nname='Fixture'\nversion='1.0.0'\n",
    )
    .unwrap();
    run(&root, &["plugin", "link", source.to_str().unwrap()]);
    let config = run(&root, &["plugin", "config-dir", "fixture"]);
    assert!(String::from_utf8_lossy(&config.stdout).contains("fixture"));
    // Locate the log file using the public store paths, then verify the CLI reads it.
    let store = noko_plugin::registry::PluginStore::open(&root.join(".noko/plugins")).unwrap();
    let id = noko_plugin::manifest::PluginId::parse("fixture").unwrap();
    let log = store.paths(&id).log_file();
    fs::create_dir_all(log.parent().unwrap()).unwrap();
    fs::write(&log, "fixture log\n").unwrap();
    assert_eq!(
        run(&root, &["plugin", "log", "fixture"]).stdout,
        b"fixture log\n"
    );
    run(&root, &["plugin", "unlink", "fixture"]);
    let listed = run(&root, &["plugin", "list", "--output", "json"]);
    let rows: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
    assert!(rows.as_array().unwrap().is_empty());
}

#[test]
fn graphql_document_success() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let out = run(&root, &["graphql", "document", "--query", "{ __typename }"]);
    let value: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(value["data"]["__typename"], "Query");
}

#[test]
fn package_status_remove_success() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    fs::create_dir(root.join("fixture")).unwrap();
    fs::write(
        root.join("fixture/noko-plugin.toml"),
        "id='fixture'\nname='Fixture'\nversion='1.0.0'\n",
    )
    .unwrap();
    fs::write(root.join("fixture/payload"), "contents").unwrap();
    run(&root, &["package", "install", "fixture"]);
    let status = run(&root, &["package", "status", "fixture", "--output", "json"]);
    let status: serde_json::Value = serde_json::from_slice(&status.stdout).unwrap();
    assert_eq!(status["packages"][0]["name"], "fixture");
    assert_eq!(status["packages"][0]["version"], "1.0.0");
    run(&root, &["package", "remove", "fixture"]);
    assert!(!root.join(".noko/packages/fixture").exists());
}

#[test]
fn workflow_usage_status_version_show_success() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let source = root.join("source");
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("workflow.json"),
        r#"{"id":"fixture","nodes":[]}"#,
    )
    .unwrap();
    run(
        &root,
        &[
            "workflow",
            "register",
            source.to_str().unwrap(),
            "--mutable",
        ],
    );
    for action in ["usage", "status"] {
        let result = run(&root, &["workflow", action, "fixture", "--output", "json"]);
        let value: serde_json::Value = serde_json::from_slice(&result.stdout).unwrap();
        assert_eq!(value["id"], "fixture");
    }
    let versions = run(
        &root,
        &["workflow", "versions", "fixture", "--output", "json"],
    );
    let versions: serde_json::Value = serde_json::from_slice(&versions.stdout).unwrap();
    let id = versions["snapshots"][0]["snapshotId"].as_str().unwrap();
    let shown = run(
        &root,
        &[
            "workflow", "version", "show", "fixture", id, "--output", "json",
        ],
    );
    let shown: serde_json::Value = serde_json::from_slice(&shown.stdout).unwrap();
    assert_eq!(shown["snapshotId"], id);
}

#[test]
fn events_schedules_inspect_success() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    fs::write(
        root.join("events.json"),
        r#"{"sources":[{"kind":"cron","id":"timer","schedule":"0 * * * * *"}],"rules":[]}"#,
    )
    .unwrap();
    let output = run(
        &root,
        &[
            "events",
            "schedules",
            "inspect",
            "timer",
            "--event-root",
            root.to_str().unwrap(),
            "--output",
            "json",
        ],
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["id"], "timer");
}

#[test]
fn package_registry_index_success() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    fs::create_dir_all(root.join("registry/packages")).unwrap();
    run(
        &root,
        &[
            "package",
            "registry",
            "index",
            "registry",
            "--destination",
            "index.json",
        ],
    );
    let index: serde_json::Value =
        serde_json::from_slice(&fs::read(root.join("index.json")).unwrap()).unwrap();
    assert!(index["packages"].as_array().unwrap().is_empty());
    run(
        &root,
        &[
            "package",
            "registry",
            "index",
            "registry",
            "--destination",
            "index.json",
            "--check",
        ],
    );
}

#[test]
fn workflow_package_success() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let source = root.join("source");
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("workflow.json"),
        r#"{"id":"sample","nodes":[]}"#,
    )
    .unwrap();
    run(
        &root,
        &[
            "workflow",
            "package",
            "init",
            "source",
            "--package-name",
            "sample",
        ],
    );
    assert!(source.join("noko-package.json").is_file());
}

#[test]
fn plugin_update_success() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let initial = root.join("initial");
    let updated = root.join("updated");
    fs::create_dir(&initial).unwrap();
    fs::create_dir(&updated).unwrap();
    fs::write(
        initial.join("noko-plugin.toml"),
        "id='fixture'\nname='Fixture'\nversion='1.0.0'\n",
    )
    .unwrap();
    fs::write(
        updated.join("noko-plugin.toml"),
        "id='fixture'\nname='Fixture'\nversion='1.1.0'\n",
    )
    .unwrap();
    run(&root, &["plugin", "install", initial.to_str().unwrap()]);
    run(
        &root,
        &["plugin", "update", "fixture", updated.to_str().unwrap()],
    );
    let output = run(&root, &["plugin", "list", "--output", "json"]);
    let records: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(records[0]["version"], "1.1.0");
}

#[test]
fn serve_status_success_against_loopback() {
    use std::{
        io::{Read, Write},
        net::TcpListener,
        time::Duration,
    };
    let home = tempfile::tempdir().unwrap();
    let root = home.path().canonicalize().unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let port = listener.local_addr().unwrap().port();
    fs::create_dir(root.join(".noko")).unwrap();
    fs::write(
        root.join(".noko/serve-web.json"),
        serde_json::json!({"host":"127.0.0.1","port":port}).to_string(),
    )
    .unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(root.join(".noko"), fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(
            root.join(".noko/serve-web.json"),
            fs::Permissions::from_mode(0o600),
        )
        .unwrap();
    }
    let server = std::thread::spawn(move || {
        let deadline = std::time::Instant::now() + Duration::from_secs(30);
        let (mut stream, _) = loop {
            match listener.accept() {
                Ok(pair) => break pair,
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        && std::time::Instant::now() < deadline =>
                {
                    std::thread::sleep(Duration::from_millis(10))
                }
                Err(e) => panic!("accept: {e}"),
            }
        };
        stream.set_nonblocking(false).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(10)))
            .unwrap();
        let mut request = [0; 1024];
        let len = stream.read(&mut request).unwrap();
        assert!(String::from_utf8_lossy(&request[..len]).starts_with("GET /healthz HTTP/1.1"));
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
            .unwrap();
    });
    let output = run(&root, &["serve", "status"]);
    server.join().unwrap();
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "ok");
}
