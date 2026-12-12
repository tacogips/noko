#![forbid(unsafe_code)]

mod common;

use common::config_db::IsolatedNokoEnv;
use std::{fs, process::Output};

fn run(env: &IsolatedNokoEnv, args: &[&str]) -> Output {
    let output = env
        .command()
        .args(args)
        .current_dir(env.home_dir())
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
        let env = IsolatedNokoEnv::new();
        let root = env.home_dir().to_path_buf();
        let output = env
            .command()
            .args(["hook", vendor, "--dry-run"])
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
    let env = IsolatedNokoEnv::new();
    run(&env, &["plugin", "config", "deny", "writer"]);
    assert!(
        String::from_utf8_lossy(&run(&env, &["plugin", "config", "show"]).stdout)
            .contains("writer")
    );
    run(&env, &["plugin", "config", "allow", "writer"]);
    run(&env, &["plugin", "config", "set-auto-install", "off"]);
    let show = run(&env, &["plugin", "config", "show"]);
    let shown = String::from_utf8_lossy(&show.stdout);
    assert!(!shown.contains("writer"));
    assert!(shown.contains("auto_install = false"));
}

#[test]
fn plugin_link_config_dir_log_unlink() {
    let env = IsolatedNokoEnv::new();
    let root = env.home_dir().to_path_buf();
    let source = root.join("fixture");
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("noko-plugin.toml"),
        "id='fixture'\nname='Fixture'\nversion='1.0.0'\n",
    )
    .unwrap();
    run(&env, &["plugin", "link", source.to_str().unwrap()]);
    let config = run(&env, &["plugin", "config-dir", "fixture"]);
    assert!(String::from_utf8_lossy(&config.stdout).contains("fixture"));
    // Locate the log file using the public store paths, then verify the CLI reads it.
    let store = noko_plugin::registry::PluginStore::open(&root.join(".noko/plugins")).unwrap();
    let id = noko_plugin::manifest::PluginId::parse("fixture").unwrap();
    let log = store.paths(&id).log_file();
    fs::create_dir_all(log.parent().unwrap()).unwrap();
    fs::write(&log, "fixture log\n").unwrap();
    assert_eq!(
        run(&env, &["plugin", "log", "fixture"]).stdout,
        b"fixture log\n"
    );
    run(&env, &["plugin", "unlink", "fixture"]);
    let listed = run(&env, &["plugin", "list", "--output", "json"]);
    let rows: serde_json::Value = serde_json::from_slice(&listed.stdout).unwrap();
    assert!(rows.as_array().unwrap().is_empty());
}

#[test]
fn graphql_document_success() {
    let env = IsolatedNokoEnv::new();
    let app_root = env.home_dir().join(".noko/nokoapp");
    fs::create_dir_all(&app_root).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for path in [app_root.parent().unwrap(), app_root.as_path()] {
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
    }
    let out = run(&env, &["graphql", "document", "--query", "{ __typename }"]);
    let value: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(value["data"]["__typename"], "Query");
}

#[test]
fn package_status_remove_success() {
    let env = IsolatedNokoEnv::new();
    let root = env.home_dir().to_path_buf();
    fs::create_dir(root.join("fixture")).unwrap();
    fs::write(
        root.join("fixture/noko-plugin.toml"),
        "id='fixture'\nname='Fixture'\nversion='1.0.0'\n",
    )
    .unwrap();
    fs::write(root.join("fixture/payload"), "contents").unwrap();
    run(&env, &["package", "install", "fixture"]);
    let status = run(&env, &["package", "status", "fixture", "--output", "json"]);
    let status: serde_json::Value = serde_json::from_slice(&status.stdout).unwrap();
    assert_eq!(status["packages"][0]["name"], "fixture");
    assert_eq!(status["packages"][0]["version"], "1.0.0");
    run(&env, &["package", "remove", "fixture"]);
    assert!(!root.join(".noko/packages/fixture").exists());
}

#[test]
fn workflow_usage_status_version_show_success() {
    let env = IsolatedNokoEnv::new();
    let root = env.home_dir().to_path_buf();
    let source = root.join("source");
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("workflow.json"),
        r#"{"id":"fixture","nodes":[{"id":"one","kind":"agent"}],"steps":[{"id":"one","nodeId":"one"}]}"#,
    )
    .unwrap();
    run(&env, &["workflow", "register", source.to_str().unwrap()]);
    for action in ["usage", "status"] {
        let result = run(&env, &["workflow", action, "fixture", "--output", "json"]);
        let value: serde_json::Value = serde_json::from_slice(&result.stdout).unwrap();
        assert_eq!(value["id"], "fixture");
    }
    let versions = run(
        &env,
        &["workflow", "versions", "fixture", "--output", "json"],
    );
    let versions: serde_json::Value = serde_json::from_slice(&versions.stdout).unwrap();
    let id = versions["snapshots"][0]["snapshotId"].as_str().unwrap();
    let shown = run(
        &env,
        &[
            "workflow", "version", "show", "fixture", id, "--output", "json",
        ],
    );
    let shown: serde_json::Value = serde_json::from_slice(&shown.stdout).unwrap();
    assert_eq!(shown["snapshotId"], id);
}

#[test]
fn events_schedules_inspect_success() {
    let env = IsolatedNokoEnv::new();
    fs::write(
        env.event_root().join("events.json"),
        r#"{"sources":[{"kind":"cron","id":"timer","schedule":"0 * * * * *"}],"rules":[]}"#,
    )
    .unwrap();
    let output = run(
        &env,
        &[
            "events",
            "schedules",
            "inspect",
            "timer",
            "--output",
            "json",
        ],
    );
    let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(result["id"], "timer");
}

#[test]
fn package_registry_index_success() {
    let env = IsolatedNokoEnv::new();
    let root = env.home_dir().to_path_buf();
    fs::create_dir_all(root.join("registry/packages")).unwrap();
    run(
        &env,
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
        &env,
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
    let env = IsolatedNokoEnv::new();
    let root = env.home_dir().to_path_buf();
    let source = root.join("source");
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("workflow.json"),
        r#"{"id":"sample","nodes":[]}"#,
    )
    .unwrap();
    run(
        &env,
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
    let env = IsolatedNokoEnv::new();
    let root = env.home_dir().to_path_buf();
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
    run(&env, &["plugin", "install", initial.to_str().unwrap()]);
    run(
        &env,
        &["plugin", "update", "fixture", updated.to_str().unwrap()],
    );
    let output = run(&env, &["plugin", "list", "--output", "json"]);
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
    let env = IsolatedNokoEnv::new();
    let root = env.home_dir().to_path_buf();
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
    let output = run(&env, &["serve", "status"]);
    server.join().unwrap();
    assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "ok");
}
