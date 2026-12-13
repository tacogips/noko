//! Opt-in measurements against the release binary, using isolated local state.
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{Read, Write},
    net::TcpStream,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

#[derive(Deserialize)]
struct Budgets {
    budget: Vec<Budget>,
}
#[derive(Deserialize)]
struct Budget {
    id: String,
    scenario: String,
    metric: String,
    budget: f64,
    platform: String,
    samples: usize,
}
#[derive(Serialize)]
struct Observation {
    id: String,
    metric: String,
    budget: f64,
    samples: Vec<f64>,
    observed: Option<f64>,
    error: Option<String>,
    status: String,
    reason: Option<String>,
}

fn binary() -> PathBuf {
    std::env::var_os("NOKO_PERF_BIN")
        .map(PathBuf::from)
        .unwrap_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).join("target/release/noko"))
}
fn command(home: &Path) -> Command {
    command_with_rss(home, false)
}
fn command_with_rss(home: &Path, rss: bool) -> Command {
    let mut cmd = if rss {
        let mut cmd = Command::new("/usr/bin/time");
        cmd.arg(if cfg!(target_os = "macos") {
            "-l"
        } else {
            "-v"
        })
        .arg(binary());
        cmd
    } else {
        Command::new(binary())
    };
    cmd.env_clear()
        .env("HOME", home)
        .env("TMPDIR", home)
        .env("NOKO_STATE_DIR", home.join("state"))
        .env("PATH", std::env::var_os("PATH").unwrap_or_default())
        .env("HTTP_PROXY", "http://127.0.0.1:9")
        .env("HTTPS_PROXY", "http://127.0.0.1:9")
        .env("ALL_PROXY", "http://127.0.0.1:9")
        .env("NO_PROXY", "localhost,127.0.0.1,::1")
        .current_dir(home);
    cmd
}
fn run(cmd: &mut Command, expected: i32) -> Result<std::process::Output, String> {
    let mut child = cmd
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| e.to_string())?;
    let mut stdout = child.stdout.take().ok_or("missing stdout")?;
    let mut stderr = child.stderr.take().ok_or("missing stderr")?;
    let stdout_reader = thread::spawn(move || {
        let mut bytes = Vec::new();
        stdout.read_to_end(&mut bytes).map(|_| bytes)
    });
    let stderr_reader = thread::spawn(move || {
        let mut bytes = Vec::new();
        stderr.read_to_end(&mut bytes).map(|_| bytes)
    });
    let deadline = Instant::now() + Duration::from_secs(60);
    let status = loop {
        if let Some(status) = child.try_wait().map_err(|e| e.to_string())? {
            break status;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err("command timed out after 60 seconds".into());
        }
        thread::sleep(Duration::from_millis(1));
    };
    let out = std::process::Output {
        status,
        stdout: stdout_reader
            .join()
            .map_err(|_| "stdout reader panicked")?
            .map_err(|e| e.to_string())?,
        stderr: stderr_reader
            .join()
            .map_err(|_| "stderr reader panicked")?
            .map_err(|e| e.to_string())?,
    };
    if out.status.code() != Some(expected) {
        return Err(format!(
            "expected exit {expected}, got {:?}: {}",
            out.status.code(),
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    Ok(out)
}
fn exclusion(name: &str) -> Result<Option<String>, String> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("examples")
        .join(name)
        .join("conformance.toml");
    let config: toml::Value = fs::read_to_string(path)
        .map_err(|e| e.to_string())?
        .parse::<toml::Value>()
        .map_err(|e| e.to_string())?;
    let scope = config
        .get("scope")
        .and_then(toml::Value::as_str)
        .ok_or("missing scope")?;
    if scope == "in-scope" {
        Ok(None)
    } else {
        Ok(Some(
            config
                .get("reason")
                .and_then(toml::Value::as_str)
                .filter(|r| !r.is_empty())
                .ok_or("missing exclusion reason")?
                .to_owned(),
        ))
    }
}
fn workflow_id(bundle: &Path) -> Result<String, String> {
    let bytes = fs::read(bundle.join("workflow.json")).map_err(|e| e.to_string())?;
    let definition: serde_json::Value =
        serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
    definition
        .get("id")
        .or_else(|| definition.get("workflowId"))
        .and_then(serde_json::Value::as_str)
        .map(ToOwned::to_owned)
        .ok_or_else(|| "missing workflow id".into())
}
fn example(home: &Path, name: &str) -> Result<f64, String> {
    let bundle = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("examples")
        .join(name);
    let config: toml::Value = fs::read_to_string(bundle.join("conformance.toml"))
        .map_err(|e| e.to_string())?
        .parse::<toml::Value>()
        .map_err(|e| e.to_string())?;
    if config["scope"].as_str() != Some("in-scope") {
        return Err(format!(
            "example {name} excluded: {}",
            config["reason"].as_str().unwrap_or("no reason")
        ));
    }
    let id = workflow_id(&bundle)?;
    for mock in config["mocks"].as_array().ok_or("missing mocks")? {
        match mock.as_str().ok_or("invalid mock")? {
            "scenario.json" | "event-source" => {}
            "local-plugin" => {
                run(
                    command(home)
                        .args([
                            "node",
                            "install",
                            "fixture-action",
                            "--scope",
                            "project",
                            "--source",
                        ])
                        .arg(&bundle),
                    0,
                )?;
            }
            other => return Err(format!("unknown mock {other}")),
        }
    }
    if bundle.join("workflow.json").is_file() {
        run(
            command(home)
                .args(["workflow", "register", "--overwrite"])
                .arg(&bundle),
            0,
        )?;
    }
    for mock in config["mocks"].as_array().ok_or("missing mocks")? {
        if mock.as_str() == Some("event-source") {
            let events =
                fs::read_to_string(bundle.join("events.json")).map_err(|e| e.to_string())?;
            let event_dir = home.join(".noko/nokoapp/events");
            fs::create_dir_all(&event_dir).map_err(|e| e.to_string())?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                for dir in [
                    home.join(".noko"),
                    home.join(".noko/nokoapp"),
                    event_dir.clone(),
                ] {
                    let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700));
                }
            }
            fs::write(
                event_dir.join("events.json"),
                events.replace("{bundle}", &id),
            )
            .map_err(|e| e.to_string())?;
        }
    }
    let bundle_str = bundle.display().to_string();
    let mut args: Vec<_> = config["argv"]
        .as_array()
        .ok_or("missing argv")?
        .iter()
        .map(|arg| {
            Ok(arg
                .as_str()
                .ok_or("non-string example argv")?
                .replace("{bundle}", &bundle_str)
                .replace("{home}", &home.display().to_string())
                .replace("{state}", &home.join("state").display().to_string()))
        })
        .collect::<Result<_, &str>>()?;
    if args.first().map(String::as_str) == Some("run")
        && args.get(1).map(String::as_str) == Some(bundle_str.as_str())
    {
        args[1] = id;
    }
    let expected = config["expected_exit"]
        .as_integer()
        .ok_or("missing expected exit")? as i32;
    let start = Instant::now();
    let out = run(command(home).args(args), expected)?;
    let elapsed = start.elapsed().as_secs_f64() * 1000.0;
    let expected_path = bundle.join("expected/stdout.json");
    let configured = serde_json::to_value(
        config
            .get("expected_stdout_json_subset")
            .ok_or("missing expected subset")?,
    )
    .map_err(|e| e.to_string())?;
    if expected_path.exists()
        || configured
            .as_object()
            .is_none_or(|object| !object.is_empty())
    {
        let actual: serde_json::Value =
            serde_json::from_slice(&out.stdout).map_err(|e| e.to_string())?;
        fn subset(expected: &serde_json::Value, actual: &serde_json::Value) -> bool {
            match (expected, actual) {
                (serde_json::Value::Object(a), serde_json::Value::Object(b)) => a
                    .iter()
                    .all(|(k, v)| b.get(k).is_some_and(|x| subset(v, x))),
                (serde_json::Value::Array(a), serde_json::Value::Array(b)) => {
                    a.len() == b.len() && a.iter().zip(b).all(|(x, y)| subset(x, y))
                }
                _ => expected == actual,
            }
        }
        if !subset(&configured, &actual) {
            return Err(format!(
                "example {name} configured output mismatch: {actual}"
            ));
        }
        if expected_path.exists() {
            let expected: serde_json::Value =
                serde_json::from_slice(&fs::read(expected_path).map_err(|e| e.to_string())?)
                    .map_err(|e| e.to_string())?;
            if !subset(&expected, &actual) {
                return Err(format!("example {name} fixture output mismatch: {actual}"));
            }
        }
    }
    Ok(elapsed)
}
struct Server {
    child: Child,
    host: String,
    port: u16,
}
impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
fn request(host: &str, port: u16, request: &str) -> Result<String, String> {
    let mut stream = TcpStream::connect((host, port)).map_err(|e| e.to_string())?;
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .map_err(|e| e.to_string())?;
    stream
        .write_all(request.as_bytes())
        .map_err(|e| e.to_string())?;
    let mut response = String::new();
    stream
        .read_to_string(&mut response)
        .map_err(|e| e.to_string())?;
    Ok(response)
}
fn server(home: &Path) -> Result<Server, String> {
    let child = command(home)
        .args(["serve", "--port", "0"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| e.to_string())?;
    let mut server = Server {
        child,
        host: String::new(),
        port: 0,
    };
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        if let Ok(data) = fs::read(home.join(".noko/serve-web.json"))
            && let Ok(value) = serde_json::from_slice::<serde_json::Value>(&data)
            && let (Some(host), Some(port)) = (value["host"].as_str(), value["port"].as_u64())
            && let Ok(port) = u16::try_from(port)
            && request(
                host,
                port,
                &format!(
                    "GET /healthz HTTP/1.1\r\nHost: {host}:{port}\r\nConnection: close\r\n\r\n"
                ),
            )
            .is_ok_and(|r| r.starts_with("HTTP/1.1 200"))
        {
            server.host = host.to_owned();
            server.port = port;
            return Ok(server);
        }
        if let Some(status) = server.child.try_wait().map_err(|e| e.to_string())? {
            return Err(format!("server exited {status}"));
        }
        if Instant::now() >= deadline {
            return Err("server did not become healthy".into());
        }
        thread::sleep(Duration::from_millis(5));
    }
}
fn sample(scenario: &str, metric: &str) -> Result<f64, String> {
    // A short root: the slice TMPDIR can push the plugin socket past the Unix path limit.
    let home = tempfile::Builder::new()
        .prefix("nk-pf-")
        .tempdir_in("/tmp")
        .map_err(|e| e.to_string())?;
    let home = home.path().canonicalize().map_err(|e| e.to_string())?;
    let start;
    if scenario == "serve" {
        start = Instant::now();
        let _server = server(&home)?;
        return Ok(start.elapsed().as_secs_f64() * 1000.0);
    }
    if scenario == "graphql" {
        let server = server(&home)?;
        let key = noko_server::api_keys::ApiKeyStore::new(&home)
            .map_err(|e| e.to_string())?
            .issue(
                noko_server::api_keys::ApiKeyIssue {
                    name: "perf".into(),
                    purpose: noko_server::api_keys::KeyPurpose::Client,
                    worker_id: None,
                    scope: noko_graphql::Scope::Operate,
                    expires_at: None,
                },
                chrono::Utc::now(),
            )
            .map_err(|e| e.to_string())?;
        let body = r#"{"query":"{ __schema { queryType { name } } }"}"#;
        let req = format!(
            "POST /graphql HTTP/1.1\r\nHost: {}:{}\r\nAuthorization: Bearer {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            server.host,
            server.port,
            key.token.as_str(),
            body.len(),
            body
        );
        start = Instant::now();
        let response = request(&server.host, server.port, &req)?;
        let elapsed = start.elapsed().as_secs_f64() * 1000.0;
        if !response.starts_with("HTTP/1.1 200")
            || !response.contains("queryType")
            || response.contains("\"errors\"")
        {
            return Err(format!("introspection failed: {response}"));
        }
        return Ok(elapsed);
    }
    if scenario == "plugin-spawn" {
        use std::os::unix::fs::PermissionsExt;
        let source = home.join("plugin-source");
        fs::create_dir_all(source.join("bin")).map_err(|e| e.to_string())?;
        fs::write(source.join("bin/run"), "#!/bin/sh\nprintf mock\n").map_err(|e| e.to_string())?;
        fs::set_permissions(source.join("bin/run"), fs::Permissions::from_mode(0o700))
            .map_err(|e| e.to_string())?;
        fs::write(source.join("noko-plugin.toml"), "id='fixture'\nname='Fixture'\nversion='1.0.0'\n[[commands]]\nname='reader'\nexecutable='bin/run'\nflags=[]\n").map_err(|e| e.to_string())?;
        run(command(&home).args(["plugin", "link"]).arg(source), 0)?;
        start = Instant::now();
        let out = run(command(&home).args(["plugin", "exec", "reader"]), 0)?;
        if out.stdout != b"mock" {
            return Err("mock plugin output mismatch".into());
        }
        return Ok(start.elapsed().as_secs_f64() * 1000.0);
    }
    if let Some(name) = scenario.strip_prefix("example-") {
        return example(&home, name);
    }
    start = Instant::now();
    let rss = metric == "rss_kib_max";
    let out = match scenario {
        "help" => run(command_with_rss(&home, rss).arg("--help"), 0)?,
        "validate" => {
            let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("examples");
            let largest = fs::read_dir(root)
                .map_err(|e| e.to_string())?
                .filter_map(Result::ok)
                .map(|e| e.path())
                .filter(|p| p.join("workflow.json").is_file())
                .max_by_key(|p| {
                    fs::metadata(p.join("workflow.json"))
                        .map(|m| m.len())
                        .unwrap_or(0)
                })
                .ok_or("no examples")?;
            run(
                command_with_rss(&home, rss)
                    .args(["workflow", "validate", "--file"])
                    .arg(largest),
                0,
            )?
        }
        _ => return Err(format!("unknown scenario {scenario}")),
    };
    if rss {
        let stderr = String::from_utf8_lossy(&out.stderr);
        let line = stderr
            .lines()
            .find(|line| {
                line.contains(if cfg!(target_os = "macos") {
                    "maximum resident set size"
                } else {
                    "Maximum resident set size (kbytes)"
                })
            })
            .ok_or("missing time RSS output")?;
        let value: f64 = if cfg!(target_os = "macos") {
            line.split_whitespace().next()
        } else {
            line.rsplit_once(':').map(|(_, value)| value.trim())
        }
        .ok_or("missing RSS value")?
        .parse::<f64>()
        .map_err(|e| e.to_string())?;
        return Ok(if cfg!(target_os = "macos") {
            value / 1024.0
        } else {
            value
        });
    }
    Ok(start.elapsed().as_secs_f64() * 1000.0)
}
fn load_budgets() -> Budgets {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    toml::from_str(
        &fs::read_to_string(root.join("testdata/audit/budgets.toml")).expect("budgets file"),
    )
    .expect("valid budgets")
}
#[test]
fn budgets_manifest_is_well_formed() {
    let budgets = load_budgets();
    let mut ids = std::collections::HashSet::new();
    for b in &budgets.budget {
        assert!(ids.insert(&b.id), "duplicate id: {}", b.id);
        assert!(matches!(
            b.metric.as_str(),
            "wall_ms_p95" | "rss_kib_max" | "startup_ms"
        ));
        assert!(b.samples >= 1);
        let excluded = b
            .scenario
            .strip_prefix("example-")
            .and_then(|name| exclusion(name).expect("valid conformance"))
            .is_some();
        assert!(b.budget > 0.0 || excluded, "missing budget for {}", b.id);
    }
    for entry in
        fs::read_dir(Path::new(env!("CARGO_MANIFEST_DIR")).join("examples")).expect("examples")
    {
        let entry = entry.expect("example entry");
        if entry.path().is_dir() {
            let name = format!("example-{}", entry.file_name().to_string_lossy());
            assert!(
                budgets.budget.iter().any(|b| b.scenario == name),
                "missing {name}"
            );
        }
    }
    for scenario in ["help", "validate", "serve", "graphql", "plugin-spawn"] {
        assert!(
            budgets.budget.iter().any(|b| b.scenario == scenario),
            "missing {scenario}"
        );
    }
}
#[test]
#[ignore = "release performance measurements are opt-in"]
fn performance_budgets() {
    let budgets = load_budgets();
    let platform = format!("{}-{}", std::env::consts::OS, std::env::consts::ARCH);
    let mut observations = Vec::new();
    let mut failed = false;
    for b in budgets
        .budget
        .into_iter()
        .filter(|b| b.platform == platform)
    {
        let mut values = Vec::new();
        let mut error = None;
        let excluded = match b.scenario.strip_prefix("example-") {
            Some(name) => match exclusion(name) {
                Ok(value) => value,
                Err(e) => {
                    error = Some(e);
                    None
                }
            },
            None => None,
        };
        if excluded.is_none() && error.is_none() {
            if b.samples == 0
                || b.budget <= 0.0
                || !matches!(
                    b.metric.as_str(),
                    "wall_ms_p95" | "startup_ms" | "rss_kib_max"
                )
            {
                error = Some("unsupported metric, zero budget or zero samples".into());
            } else {
                // Warm the executable once; cold samples still use a fresh HOME and state each time.
                if let Err(e) = sample(&b.scenario, &b.metric) {
                    error = Some(e);
                }
                if error.is_none() {
                    for _ in 0..b.samples {
                        match sample(&b.scenario, &b.metric) {
                            Ok(value) => values.push(value),
                            Err(e) => {
                                error = Some(e);
                                break;
                            }
                        }
                    }
                }
            }
        }
        values.sort_by(f64::total_cmp);
        let observed = if values.len() == b.samples && !values.is_empty() {
            Some(if b.metric == "rss_kib_max" {
                values[values.len() - 1]
            } else {
                values[((values.len() * 95).div_ceil(100)) - 1]
            })
        } else {
            None
        };
        if excluded.is_none() && (error.is_some() || observed.is_none_or(|v| v > b.budget)) {
            failed = true;
        }
        observations.push(Observation {
            id: b.id,
            metric: b.metric,
            budget: b.budget,
            samples: values,
            observed,
            error,
            status: if excluded.is_some() {
                "excluded"
            } else {
                "measured"
            }
            .into(),
            reason: excluded,
        });
    }
    if observations.is_empty() {
        failed = true;
    }
    let rev = Command::new("git")
        .args(["rev-parse", "HEAD"])
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned());
    let output = std::env::var_os("NOKO_PERF_OUT").expect("NOKO_PERF_OUT is required");
    let report = serde_json::json!({ "platform": platform, "rev": rev, "generated_at": chrono::Utc::now().to_rfc3339(), "results": observations });
    fs::write(
        output,
        serde_json::to_vec_pretty(&report).expect("serialize observations"),
    )
    .expect("write observations");
    assert!(!failed, "performance budgets failed; see NOKO_PERF_OUT");
}
