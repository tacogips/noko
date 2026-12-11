use noko_parity::{
    CaseId, Netguard, ParityCase, PinnedProduct, ProductRunner, Step,
    runner::ChildProductRunner,
    sandbox::{IsolatedHome, canary::HomeCanary},
};
use std::{fs, path::PathBuf};

fn fixture() -> PinnedProduct {
    PinnedProduct {
        name: "fake".into(),
        version: "1".into(),
        source_rev: "test".into(),
        inventory_rev: "test".into(),
        binary_path: PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/fake-product.sh"),
        sha256: "test".into(),
        platform: "test".into(),
    }
}
fn case(steps: Vec<Step>, guard: Netguard) -> ParityCase {
    ParityCase {
        id: CaseId("fake-case".into()),
        products: vec!["fake".into()],
        netguard: guard,
        fixture: None,
        private_fixture_dirs: vec![],
        env: Default::default(),
        ports: vec![],
        agent_script: None,
        expected_noko: None,
        steps,
        companions: vec![],
        mocks: vec![],
        http_mocks: vec![],
        normalize: vec![],
        compare: vec![],
    }
}
fn runner(home: &IsolatedHome) -> ChildProductRunner {
    let mut runner = ChildProductRunner::new(home.path("logs"));
    runner.real_home = Some(home.path("home"));
    runner
}
fn cli(arg: &str, timeout_ms: u64) -> Step {
    Step::Cli {
        args: vec![arg.into()],
        timeout_ms,
        env: Default::default(),
    }
}
#[test]
fn env_is_isolated() {
    let temp = IsolatedHome::new(false).unwrap();
    let e = runner(&temp)
        .run_case(&fixture(), &case(vec![cli("env", 2000)], Netguard::Proxy))
        .unwrap();
    let out = &e.steps[0].stdout;
    assert!(out.contains("RIELA_SESSION_STORE="));
    assert!(out.contains("NOKO_STATE_DIR="));
    assert!(out.contains("HTTP_PROXY=http://127.0.0.1:"));
    assert!(!out.contains("CARGO_HOME="));
    assert!(!out.contains("AWS_SECRET_ACCESS_KEY="));
    assert!(!out.contains(&format!("HOME={}\n", std::env::var("HOME").unwrap())));
}
#[test]
fn timeout_terminates_group() {
    let temp = IsolatedHome::new(false).unwrap();
    let start = std::time::Instant::now();
    let e = runner(&temp).run_case(
        &fixture(),
        &case(vec![cli("timeout", 100)], Netguard::Proxy),
    );
    assert!(e.unwrap_err().to_string().contains("timed out"));
    assert!(start.elapsed().as_secs() < 3);
}
#[test]
fn canary_detects_change() {
    let temp = IsolatedHome::new(false).unwrap();
    let home = temp.path("home");
    let before = HomeCanary::capture(&home).unwrap();
    fs::create_dir(home.join(".noko")).unwrap();
    fs::write(home.join(".noko/leak"), "x").unwrap();
    assert!(!before.unchanged().unwrap());
}
#[test]
fn snapshot_hashes_declared_files() {
    let temp = IsolatedHome::new(false).unwrap();
    let e = runner(&temp)
        .run_case(
            &fixture(),
            &case(
                vec![
                    cli("write", 2000),
                    Step::FsSnapshot {
                        root: None,
                        exclude: vec![],
                        paths: vec!["*.txt".into()],
                        timeout_ms: 1000,
                    },
                ],
                Netguard::Proxy,
            ),
        )
        .unwrap();
    assert_eq!(
        e.steps[1].fs_snapshot["artifact.txt"]
            .as_str()
            .unwrap()
            .len(),
        64
    );
}
#[cfg(target_os = "macos")]
#[test]
fn sandbox_denies_non_loopback() {
    let temp = IsolatedHome::new(false).unwrap();
    let e = runner(&temp)
        .run_case(
            &fixture(),
            &case(vec![cli("outbound", 3000)], Netguard::Sandbox),
        )
        .unwrap();
    assert_eq!(e.steps[0].exit, Some(7));
    assert!(e.steps[0].stderr.contains("Operation not permitted"));
}

#[test]
fn daemon_restarts_signals_and_waits() {
    let temp = IsolatedHome::new(false).unwrap();
    let steps = vec![
        Step::DaemonStart {
            env: Default::default(),
            args: vec!["daemon".into()],
            timeout_ms: 2000,
            ready_file: Some("ready".into()),
            port: None,
            ready_port: None,
        },
        Step::Restart { timeout_ms: 2000 },
        Step::Signal {
            signal: "TERM".into(),
            timeout_ms: 1000,
        },
        Step::Wait { timeout_ms: 2000 },
        Step::FsSnapshot {
            root: None,
            exclude: vec![],
            paths: vec!["starts".into()],
            timeout_ms: 1000,
        },
    ];
    let evidence = runner(&temp)
        .run_case(&fixture(), &case(steps, Netguard::Proxy))
        .unwrap();
    assert_eq!(evidence.steps.len(), 5);
    assert_eq!(evidence.steps[3].exit, Some(0));
    assert_eq!(
        evidence.steps[4].fs_snapshot["starts"]
            .as_str()
            .unwrap()
            .len(),
        64
    );
}
#[test]
fn reads_mock_and_shim_traces() {
    let temp = IsolatedHome::new(false).unwrap();
    let evidence = runner(&temp)
        .run_case(&fixture(), &case(vec![cli("trace", 2000)], Netguard::Proxy))
        .unwrap();
    assert_eq!(evidence.steps[0].mock_trace[0]["request"], "mock");
    assert_eq!(evidence.steps[0].exec_log[0]["executable"], "shim");
}
#[test]
fn snapshot_zero_timeout_fails() {
    let temp = IsolatedHome::new(false).unwrap();
    let result = runner(&temp).run_case(
        &fixture(),
        &case(
            vec![Step::FsSnapshot {
                root: None,
                exclude: vec![],
                paths: vec!["*".into()],
                timeout_ms: 0,
            }],
            Netguard::Proxy,
        ),
    );
    assert!(result.unwrap_err().to_string().contains("timed out"));
}
#[test]
fn loopback_http_and_graphql_capture_responses() {
    use std::{
        io::{Read, Write},
        net::TcpListener,
        thread,
    };
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        for _ in 0..2 {
            let (mut stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(std::time::Duration::from_secs(2)))
                .unwrap();
            let mut buffer = [0; 8192];
            let _ = stream.read(&mut buffer).unwrap();
            stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}").unwrap();
        }
    });
    let temp = IsolatedHome::new(false).unwrap();
    let url = format!("http://{address}/api");
    let steps = vec![
        Step::Http {
            method: "GET".into(),
            url: url.clone(),
            body: None,
            headers: Default::default(),
            timeout_ms: 2000,
        },
        Step::GraphQl {
            url,
            query: "{ ok }".into(),
            timeout_ms: 2000,
        },
    ];
    let result = runner(&temp).run_case(&fixture(), &case(steps, Netguard::Proxy));
    server.join().unwrap();
    let evidence = result.unwrap();
    for step in evidence.steps {
        assert_eq!(step.api_responses[0]["status"], 200);
        assert_eq!(step.api_responses[0]["body"]["ok"], true);
    }
}

#[test]
fn declared_mock_http_headers_and_stream_are_exposed() {
    use noko_parity::mocks::declared::{MockResponse, MockRoute, MockSpec};
    let temp = IsolatedHome::new(false).unwrap();
    let mut scenario = case(
        vec![
            Step::Http {
                method: "GET".into(),
                url: "${mock:vendor}/api".into(),
                body: None,
                headers: [("Authorization".into(), "Bearer synthetic".into())].into(),
                timeout_ms: 2000,
            },
            Step::HttpStream {
                url: "${mock:vendor}/events".into(),
                headers: Default::default(),
                timeout_ms: 2000,
                max_events: Some(2),
            },
        ],
        Netguard::Proxy,
    );
    let response = |body: &str| MockResponse {
        status: 200,
        body: body.into(),
        delay_ms: 0,
        truncate_at: None,
        redirect: None,
    };
    scenario.http_mocks = vec![MockSpec {
        name: "vendor".into(),
        routes: vec![
            MockRoute {
                method: "GET".into(),
                path: "/api".into(),
                responses: vec![response("{\"ok\":true}")],
            },
            MockRoute {
                method: "GET".into(),
                path: "/events".into(),
                responses: vec![response("data: {\"n\":1}\n\ndata: {\"n\":2}\n\n")],
            },
        ],
    }];
    let evidence = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    assert_eq!(evidence.steps[0].mock_trace_delta.len(), 1);
    assert_eq!(evidence.steps[1].mock_trace.len(), 2);
    assert_eq!(evidence.steps[1].mock_trace_delta.len(), 1);
    assert_eq!(evidence.steps[1].mock_trace_delta[0]["path"], "/events");
    assert_eq!(evidence.steps[0].api_responses[0]["body"]["ok"], true);
    assert_eq!(
        evidence.steps[0].mock_trace[0]["headers"]["authorization"],
        "<redacted>"
    );
    assert_eq!(
        evidence.steps[1].events,
        vec![serde_json::json!({"n":1}), serde_json::json!({"n":2})]
    );
}

#[test]
fn daemon_binds_port_expanded_only_in_fixture() {
    let temp = IsolatedHome::new(false).unwrap();
    let mut scenario = case(
        vec![
            Step::DaemonStart {
                env: Default::default(),
                args: vec!["daemon-config".into()],
                timeout_ms: 2000,
                ready_file: Some("ready".into()),
                port: None,
                ready_port: None,
            },
            Step::Shutdown {
                signal: "TERM".into(),
                timeout_ms: 2000,
                port: None,
            },
        ],
        Netguard::Proxy,
    );
    scenario.fixture = Some("features/_examples/fixtures/interpolation".into());
    scenario.ports = vec!["api".into()];
    let evidence = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    assert_eq!(evidence.steps.len(), 2);
}

#[test]
fn graceful_shutdown_waits_for_daemon_exit() {
    let temp = IsolatedHome::new(false).unwrap();
    let scenario = case(
        vec![
            Step::DaemonStart {
                env: Default::default(),
                args: vec!["daemon".into()],
                timeout_ms: 2000,
                ready_file: Some("ready".into()),
                port: None,
                ready_port: None,
            },
            Step::Shutdown {
                signal: "TERM".into(),
                timeout_ms: 2000,
                port: None,
            },
        ],
        Netguard::Proxy,
    );
    let evidence = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    assert_eq!(evidence.steps[1].exit, Some(0));
    assert_eq!(evidence.steps[1].exit_class.as_deref(), Some("success"));
}

#[test]
fn daemon_readiness_uses_allocated_named_port() {
    let temp = IsolatedHome::new(false).unwrap();
    let mut scenario = case(
        vec![Step::DaemonStart {
            env: Default::default(),
            args: vec!["daemon-port".into(), "${port:api}".into()],
            timeout_ms: 2000,
            ready_file: None,
            port: None,
            ready_port: Some("${port:api}".into()),
        }],
        Netguard::Proxy,
    );
    scenario.ports.push("api".into());
    let result = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    assert_eq!(result.steps.len(), 1);
}

#[test]
fn shutdown_waits_for_named_port_release() {
    let temp = IsolatedHome::new(false).unwrap();
    let mut scenario = case(
        vec![
            Step::DaemonStart {
                env: Default::default(),
                args: vec!["daemon-port".into(), "${port:api}".into()],
                timeout_ms: 2000,
                ready_file: None,
                port: None,
                ready_port: Some("${port:api}".into()),
            },
            Step::Shutdown {
                signal: "TERM".into(),
                timeout_ms: 2000,
                port: Some("${port:api}".into()),
            },
        ],
        Netguard::Proxy,
    );
    scenario.ports.push("api".into());
    let evidence = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    assert_eq!(evidence.steps.len(), 2);
}

#[test]
fn shutdown_fails_when_port_remains_held() {
    let holder = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = holder.local_addr().unwrap().port();
    let temp = IsolatedHome::new(false).unwrap();
    let scenario = case(
        vec![
            Step::DaemonStart {
                env: Default::default(),
                args: vec!["daemon-signaled".into()],
                timeout_ms: 2000,
                ready_file: Some("ready".into()),
                port: None,
                ready_port: None,
            },
            Step::Shutdown {
                signal: "TERM".into(),
                timeout_ms: 300,
                port: Some(port.to_string()),
            },
        ],
        Netguard::Proxy,
    );
    let error = runner(&temp).run_case(&fixture(), &scenario).unwrap_err();
    assert!(error.to_string().contains("daemon port not released"));
}

#[cfg(target_os = "macos")]
#[test]
fn proxy_records_allowed_loopback_request() {
    use std::{
        io::{Read, Write},
        net::TcpListener,
        thread,
    };
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let url = format!("http://{}/", listener.local_addr().unwrap());
    let server = thread::spawn(move || {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        loop {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    stream.set_nonblocking(false).unwrap();
                    let mut data = [0; 4096];
                    assert!(stream.read(&mut data).unwrap() > 0);
                    stream
                        .write_all(
                            b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
                        )
                        .unwrap();
                    break;
                }
                Err(error)
                    if error.kind() == std::io::ErrorKind::WouldBlock
                        && std::time::Instant::now() < deadline =>
                {
                    thread::sleep(std::time::Duration::from_millis(10))
                }
                Err(error) => panic!("loopback server failed: {error}"),
            }
        }
    });
    let temp = IsolatedHome::new(false).unwrap();
    let scenario = case(
        vec![Step::Cli {
            args: vec!["proxy".into(), url],
            timeout_ms: 3000,
            env: Default::default(),
        }],
        Netguard::Proxy,
    );
    let result = runner(&temp).run_case(&fixture(), &scenario);
    server.join().unwrap();
    let evidence = result.unwrap();
    assert_eq!(evidence.steps[0].exit, Some(0));
    assert_eq!(evidence.steps[0].egress_log[0]["allowed"], true);
}

#[cfg(target_os = "macos")]
#[test]
fn proxy_rejects_and_records_non_loopback_request() {
    let temp = IsolatedHome::new(false).unwrap();
    let scenario = case(
        vec![Step::Cli {
            args: vec!["proxy".into(), "http://192.0.2.1/".into()],
            timeout_ms: 3000,
            env: Default::default(),
        }],
        Netguard::Proxy,
    );
    let error = runner(&temp).run_case(&fixture(), &scenario).unwrap_err();
    assert!(
        error
            .to_string()
            .contains("egress proxy recorded a prohibited attempt")
    );
    let log: serde_json::Value =
        serde_json::from_slice(&fs::read(temp.path("logs/fake/fake-case/egress.json")).unwrap())
            .unwrap();
    assert_eq!(log[0]["allowed"], false);
    assert_eq!(log[0]["destination"], "http://192.0.2.1/");
}

#[test]
fn bounded_run_signals_and_records_distinct_exit_class() {
    let temp = IsolatedHome::new(false).unwrap();
    let scenario = case(
        vec![Step::BoundedRun {
            env: Default::default(),
            args: vec!["timeout".into()],
            duration_ms: 100,
            signal: "TERM".into(),
            timeout_ms: 2000,
        }],
        Netguard::Proxy,
    );
    let started = std::time::Instant::now();
    let evidence = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    assert_eq!(evidence.steps[0].exit_class.as_deref(), Some("bounded-run"));
    assert!(started.elapsed() < std::time::Duration::from_secs(3));
}

#[test]
fn filesystem_snapshots_honor_root_include_and_exclude() {
    let temp = IsolatedHome::new(false).unwrap();
    let snapshot = || Step::FsSnapshot {
        root: Some("${fixture}".into()),
        paths: vec!["*.txt".into()],
        exclude: vec!["sample.txt".into()],
        timeout_ms: 1000,
    };
    let mut scenario = case(
        vec![snapshot(), cli("write", 2000), snapshot()],
        Netguard::Proxy,
    );
    scenario.fixture = Some("features/_examples/fixtures/interpolation".into());
    scenario.ports.push("api".into());
    let evidence = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    assert_eq!(evidence.steps[0].fs_snapshot, serde_json::json!({}));
    assert!(evidence.steps[2].fs_snapshot.get("artifact.txt").is_some());
    assert!(evidence.steps[2].fs_snapshot.get("sample.txt").is_none());
}

#[test]
fn chunked_json_stream_stops_at_event_count() {
    use std::{
        io::{Read, Write},
        net::TcpListener,
        thread,
        time::{Duration, Instant},
    };
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut request = [0; 4096];
        assert!(stream.read(&mut request).unwrap() > 0);
        let body = b"{\"n\":1}\n{\"n\":2}\n";
        write!(stream, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: application/x-ndjson\r\n\r\n{:x}\r\n", body.len()).unwrap();
        stream.write_all(body).unwrap();
        stream.write_all(b"\r\n").unwrap();
        thread::sleep(Duration::from_secs(2));
    });
    let temp = IsolatedHome::new(false).unwrap();
    let scenario = case(
        vec![Step::HttpStream {
            url: format!("http://{address}/events"),
            headers: Default::default(),
            timeout_ms: 4000,
            max_events: Some(2),
        }],
        Netguard::Proxy,
    );
    let start = Instant::now();
    let result = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    assert!(start.elapsed() < Duration::from_secs(1));
    assert_eq!(
        result.steps[0].events,
        vec![serde_json::json!({"n":1}), serde_json::json!({"n":2})]
    );
    server.join().unwrap();
}

#[test]
fn relative_executable_is_resolved_before_isolated_cwd() {
    let temp = IsolatedHome::new(false).unwrap();
    let mut product = fixture();
    let cwd = std::env::current_dir().unwrap();
    product.binary_path = product.binary_path.strip_prefix(cwd).unwrap().to_path_buf();
    assert!(product.binary_path.is_relative());
    let evidence = runner(&temp)
        .run_case(&product, &case(vec![cli("write", 2000)], Netguard::Sandbox))
        .unwrap();
    assert_eq!(evidence.steps[0].exit, Some(0));
}

#[test]
fn graceful_shutdown_classifies_failure_and_signal() {
    for (arg, class) in [
        ("daemon-failure", "failure"),
        ("daemon-signaled", "signaled"),
    ] {
        let temp = IsolatedHome::new(false).unwrap();
        let scenario = case(
            vec![
                Step::DaemonStart {
                    env: Default::default(),
                    args: vec![arg.into()],
                    timeout_ms: 2000,
                    ready_file: Some("ready".into()),
                    port: None,
                    ready_port: None,
                },
                Step::Shutdown {
                    signal: "TERM".into(),
                    timeout_ms: 2000,
                    port: None,
                },
            ],
            Netguard::Proxy,
        );
        let evidence = runner(&temp).run_case(&fixture(), &scenario).unwrap();
        assert_eq!(evidence.steps[1].exit_class.as_deref(), Some(class));
    }
}

#[test]
fn step_environment_and_background_signal_are_recorded() {
    let temp = IsolatedHome::new(false).unwrap();
    let mut scenario = case(
        vec![
            Step::Cli {
                args: vec!["env".into()],
                timeout_ms: 2000,
                env: [("PARITY_TEST".into(), "${home}/step".into())].into(),
            },
            Step::CliStart {
                handle: "job".into(),
                args: vec!["timeout".into()],
                env: Default::default(),
            },
            Step::CliSignal {
                handle: "job".into(),
                signal: "TERM".into(),
                timeout_ms: 2000,
                ready_file: None,
            },
            Step::CliWait {
                handle: "job".into(),
                timeout_ms: 2000,
            },
        ],
        Netguard::Proxy,
    );
    scenario.env.insert("PARITY_TEST".into(), "case".into());
    let evidence = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    assert!(
        evidence.steps[0]
            .stdout
            .contains("PARITY_TEST=${home}/step")
    );
    assert_eq!(evidence.steps[3].exit_class.as_deref(), Some("signaled"));
}

#[test]
fn local_git_setup_and_tracking_are_recorded() {
    let temp = IsolatedHome::new(false).unwrap();
    let scenario = case(
        vec![
            Step::GitSetup {
                timeout_ms: 5000,
                checkout_untracked: false,
            },
            Step::GitInspect { timeout_ms: 5000 },
        ],
        Netguard::Proxy,
    );
    let evidence = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    let config = &evidence.steps[1].api_responses[0];
    assert_eq!(config["remote"], "${case_tmp}/remote.git");
    assert!(config["tracking"].as_str().unwrap().starts_with("origin/"));
}

#[test]
fn local_git_setup_preserves_preseeded_fixture() {
    let temp = IsolatedHome::new(false).unwrap();
    let mut scenario = case(
        vec![
            Step::GitSetup {
                timeout_ms: 5000,
                checkout_untracked: false,
            },
            Step::GitInspect { timeout_ms: 5000 },
            Step::FsSnapshot {
                root: None,
                exclude: vec![],
                paths: vec!["noko/synthetic-agent/workflow.json".into()],
                timeout_ms: 1000,
            },
        ],
        Netguard::Proxy,
    );
    scenario.fixture = Some("features/_examples/fixtures/agent-workflow".into());
    let evidence = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    assert!(
        evidence.steps[1].api_responses[0]["tracking"]
            .as_str()
            .unwrap()
            .starts_with("origin/")
    );
    assert!(
        evidence.steps[2]
            .fs_snapshot
            .get("noko/synthetic-agent/workflow.json")
            .is_some()
    );
}

#[test]
fn local_git_setup_can_checkout_untracked_branch() {
    let temp = IsolatedHome::new(false).unwrap();
    let scenario = case(
        vec![
            Step::GitSetup {
                timeout_ms: 5000,
                checkout_untracked: true,
            },
            Step::FsSnapshot {
                root: None,
                exclude: vec![],
                paths: vec![".git/HEAD".into()],
                timeout_ms: 1000,
            },
            Step::GitInspect { timeout_ms: 5000 },
        ],
        Netguard::Proxy,
    );
    let evidence = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    assert_eq!(
        evidence.steps[1].fs_snapshot[".git/HEAD"],
        "e36d92e868534d642e71c0cf04dd93a9e4f20308ba6dd38dc67d69c842ed3599"
    );
    assert_eq!(evidence.steps[2].api_responses[0]["tracking"], "");
    assert_eq!(
        evidence.steps[2].api_responses[0]["remote"],
        "${case_tmp}/remote.git"
    );
}

#[test]
fn daemon_readiness_rejects_a_port_owned_by_another_process() {
    let occupied = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = occupied.local_addr().unwrap().port();
    let temp = IsolatedHome::new(false).unwrap();
    let result = runner(&temp).run_case(
        &fixture(),
        &case(
            vec![Step::DaemonStart {
                args: vec!["daemon-bind".into(), port.to_string()],
                env: Default::default(),
                timeout_ms: 3000,
                ready_file: None,
                port: Some(port),
                ready_port: None,
            }],
            Netguard::Proxy,
        ),
    );
    let message = result.unwrap_err().to_string();
    assert!(message.contains("exited before ready"), "{message}");
    assert!(message.contains("exit="), "{message}");
    assert!(message.contains("stderr="), "{message}");
}

#[test]
fn case_environment_reaches_step_without_override() {
    let temp = IsolatedHome::new(false).unwrap();
    let mut scenario = case(vec![cli("env", 2000)], Netguard::Proxy);
    scenario
        .env
        .insert("PARITY_CASE_VALUE".into(), "case-value".into());
    let evidence = runner(&temp).run_case(&fixture(), &scenario).unwrap();
    assert!(
        evidence.steps[0]
            .stdout
            .contains("PARITY_CASE_VALUE=case-value")
    );
}

#[test]
fn product_invokes_provisioned_agent_from_case_environment() {
    let temp = IsolatedHome::new(false).unwrap();
    let mut product = fixture();
    product.binary_path =
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/agent-product.sh");
    let mut scenario = case(vec![cli("run", 5000)], Netguard::Proxy);
    scenario.agent_script = Some(noko_parity::mocks::acp_agent::AcpScript {
        text: "synthetic".into(),
        model: Some("synthetic".into()),
        request_permission: false,
        wait_for_cancel: false,
    });
    scenario
        .env
        .insert("PARITY_AGENT".into(), "${agent:cursor}".into());
    let evidence = runner(&temp).run_case(&product, &scenario).unwrap();
    assert_eq!(evidence.steps[0].exit, Some(0));
    assert!(evidence.steps[0].stdout.contains("synthetic-cursor"));
}

#[test]
fn product_overrides_select_args_and_merge_environment() {
    let temp = IsolatedHome::new(false).unwrap();
    let step: Step = serde_json::from_value(serde_json::json!({
        "kind":"cli", "args":["write"], "timeout_ms":2000,
        "args_noko":["env"], "env_noko":{"PARITY_OVERRIDE":"selected"},
        "difference":"DIFF-EXAMPLE"
    }))
    .unwrap();
    let mut product = fixture();
    product.name = "noko".into();
    let evidence = runner(&temp)
        .run_case(&product, &case(vec![step], Netguard::Proxy))
        .unwrap();
    assert!(
        evidence.steps[0]
            .stdout
            .contains("PARITY_OVERRIDE=selected")
    );
}

#[test]
fn source_output_mismatch_survives_prior_step_interpolation() {
    use noko_parity::{EvidenceComparator, ParityVerdict, compare::Comparator};
    let first = Step::Cli {
        args: vec![
            "json".into(),
            "${product}-identifier".into(),
            "${product}-different".into(),
        ],
        timeout_ms: 2000,
        env: Default::default(),
    };
    let second = Step::Cli {
        args: vec!["env".into()],
        timeout_ms: 2000,
        env: [("PARITY_VALUE".into(), "${step:0:/field}".into())].into(),
    };
    let mut scenario = case(vec![first, second], Netguard::Proxy);
    scenario.compare = vec![
        serde_json::from_value(
            serde_json::json!({"projection":"/steps/0/stdout", "rule":"equivalent"}),
        )
        .unwrap(),
    ];
    let run = |name: &str| {
        let home = IsolatedHome::new(false).unwrap();
        let mut product = fixture();
        product.name = name.into();
        runner(&home).run_case(&product, &scenario).unwrap()
    };
    let riela = run("riela");
    let noko = run("noko");
    assert!(riela.steps[0].stdout.contains("riela-identifier"));
    assert!(noko.steps[0].stdout.contains("noko-identifier"));
    assert!(
        noko.steps[1]
            .stdout
            .contains("PARITY_VALUE=${step:0:/field}")
    );
    let comparator = Comparator {
        netguard_available: true,
        riela_sha256: riela.binary_sha256.clone(),
        noko_sha256: noko.binary_sha256.clone(),
        normalization: Default::default(),
        expected: Default::default(),
        differences: vec![],
    };
    assert!(matches!(
        comparator.compare(&scenario, &riela, &noko).unwrap(),
        ParityVerdict::Mismatch { .. }
    ));
    assert_eq!(riela.steps[0].events[0]["field"], "riela-identifier");
    assert_eq!(noko.steps[0].events[0]["field"], "noko-identifier");
    scenario.compare[0].projection = "/steps/0/events/0/field".into();
    assert!(matches!(
        comparator.compare(&scenario, &riela, &noko).unwrap(),
        ParityVerdict::Mismatch { .. }
    ));
}

#[test]
fn unresolved_prior_step_fails_case() {
    let temp = IsolatedHome::new(false).unwrap();
    let step = Step::Cli {
        args: vec!["env".into()],
        timeout_ms: 2000,
        env: [("PARITY_VALUE".into(), "${step:0:/missing}".into())].into(),
    };
    let error = runner(&temp)
        .run_case(&fixture(), &case(vec![step], Netguard::Proxy))
        .unwrap_err();
    assert!(error.to_string().contains("unresolved prior-step token"));
}

#[test]
fn standalone_executable_step_runs_declared_program() {
    let temp = IsolatedHome::new(false).unwrap();
    let program = fixture().binary_path.to_string_lossy().into_owned();
    let step: Step = serde_json::from_value(serde_json::json!({
        "kind": "executable", "program": program, "args": ["env"], "timeout_ms": 2000
    }))
    .unwrap();
    let e = runner(&temp)
        .run_case(&fixture(), &case(vec![step], Netguard::Proxy))
        .unwrap();
    assert_eq!(e.steps[0].exit, Some(0));
    assert!(e.steps[0].stdout.contains("NOKO_STATE_DIR="));
}

#[test]
fn only_explicit_reference_timeout_is_accepted() {
    let temp = IsolatedHome::new(false).unwrap();
    let mut runner = runner(&temp);
    runner.expected_reference_timeouts.push(0);
    let mut target = fixture();
    target.name = "riela".into();
    let evidence = runner
        .run_case(&target, &case(vec![cli("timeout", 100)], Netguard::Proxy))
        .unwrap();
    assert_eq!(evidence.steps[0].exit_class.as_deref(), Some("timeout"));
    target.name = "noko".into();
    assert!(
        runner
            .run_case(&target, &case(vec![cli("timeout", 100)], Netguard::Proxy))
            .is_err()
    );
}
