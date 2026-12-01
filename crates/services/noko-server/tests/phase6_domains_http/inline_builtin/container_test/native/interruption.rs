//! Real-engine owner interruption and deadline coverage. The image's /fixture
//! must print `d22-interrupt-started\n`, flush, and wait indefinitely.
use super::*;
use noko_adapter::{NativeBrokerRecovery, take_quarantined_native_broker_recovery};
use noko_graphql::execution::{
    ExecutionPrincipal, ExecutionProvider, SqliteExecutionProvider, StopSessionInput,
};

fn engine_query(runtime: ContainerRuntime, runner: &str, args: &[&str]) -> String {
    let socket = format!(
        "unix://{}",
        std::env::var("NOKO_D22_ENGINE_SOCKET").unwrap()
    );
    let mut command = Command::new(runner);
    match runtime {
        ContainerRuntime::Docker => command.args(["--host", &socket]),
        ContainerRuntime::Podman => command.args(["--remote", "--url", &socket]),
        other => panic!("unsupported fixture engine: {other:?}"),
    };
    let output = command.args(args).output().unwrap();
    assert!(
        output.status.success(),
        "engine query failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap()
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn run(
    address: std::net::SocketAddr,
    control: &Arc<SqliteExecutionProvider>,
    store: &Arc<SqliteStore>,
    native: &Arc<NativeFixture>,
    source: &Path,
    stage: &Path,
    custody: &mut Custody,
    uid: u32,
    gid: u32,
    image: &str,
    journal: &Path,
    registry: &Path,
    registry_text: &impl Fn(&str) -> String,
    inventory: &ContainerInventory,
    policy: &noko_sandbox::SandboxPolicy,
    host_paths: &noko_sandbox::HostPaths,
    limits: noko_sandbox::ContainerLimits,
    engine: &Arc<HostEngineConfig>,
    broker: &Arc<noko_server::builtin_execution::LinuxNodeBroker>,
    runtime: ContainerRuntime,
    runner: &str,
) {
    assert!(take_quarantined_native_broker_recovery().is_empty());
    fs::write(registry, registry_text(image)).unwrap();
    let spec: noko_workflow::instance::sandbox::Sandbox =
        serde_json::from_str(r#"{"backend":"container"}"#).unwrap();
    let selected = ContainerRegistry::parse_toml(&registry_text(image))
        .unwrap()
        .resolve_workflow_sandbox(&spec, &EnvMap::new(), inventory)
        .unwrap()
        .unwrap();
    let WorkflowContainer::Resolved(target) = selected else {
        panic!("unresolved target")
    };
    for cancel in [true, false] {
        let (provision, mut principal, mut child, names) = staged(source, stage, custody, uid, gid);
        let attempt = fs::read_dir(journal)
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .filter_map(|path| {
                let name = path.file_name()?.to_str()?;
                let attempt = name.strip_prefix("lease-")?;
                let bytes = fs::read(&path).ok()?;
                let record: Value = serde_json::from_slice(&bytes).ok()?;
                record["slots"]
                    .as_array()?
                    .iter()
                    .any(|slot| {
                        slot["stage"]
                            .as_str()
                            .is_some_and(|name| names.iter().any(|expected| expected == name))
                    })
                    .then(|| attempt.to_owned())
            })
            .next()
            .expect("exact stage lease");
        let mut command = CommandSpec::new("/fixture");
        command.inherit_env = false;
        command.stdin = Some(Vec::new());
        let admitted = validate_sandbox_policy(policy, host_paths).unwrap();
        let grant = HostNativeGrant::new(
            provision,
            target.clone(),
            engine.clone(),
            &command,
            &admitted,
            limits,
        )
        .unwrap_or_else(|failure| panic!("grant binding failed: {}", failure.error));
        broker
            .provision(target.clone(), grant, principal.try_clone().unwrap())
            .unwrap();
        let launched_at = tokio::time::Instant::now();
        let mut launch = tokio::spawn(async move {
            post(address, "Authorization: Bearer operate\r\n", "mutation { executeWorkflow(input: {workflowName: \"default\", maxSteps: 1}) { sessionId status } }").await
        });
        let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        let id = loop {
            assert!(
                !launch.is_finished(),
                "execution ended before fixture start"
            );
            // The fixture owns its isolated daemon. List it directly since
            // Podman ancestor filters need a different image reference form.
            let ids = engine_query(
                runtime,
                runner,
                &["ps", "--no-trunc", "--format", "{{.ID}}"],
            );
            let ids: Vec<_> = ids.lines().collect();
            assert!(ids.len() <= 1, "unexpected matching containers");
            if let Some(id) = ids.first() {
                let logs = engine_query(runtime, runner, &["logs", id]);
                if logs.contains("d22-interrupt-started\n") {
                    break (*id).to_owned();
                }
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "fixture did not start"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        };
        assert_eq!(id.len(), 64);
        assert!(names.iter().all(|name| stage.join(name).exists()));
        assert!(!journal.join(format!("released-{attempt}")).exists());
        if cancel {
            let session: String = store.transaction(|tx| Ok(tx.connection().query_row(
                "SELECT session_id FROM workflow_execution_owners WHERE owner = 'fixture' ORDER BY rowid DESC LIMIT 1", [], |row| row.get(0)).unwrap())).unwrap();
            let result = control
                .stop_session(
                    &ExecutionPrincipal {
                        id: "fixture".into(),
                        locally_trusted: true,
                        scope: Scope::Operate,
                    },
                    StopSessionInput {
                        workflow_id: "default".into(),
                        session_id: session,
                        reason: None,
                        manager_session_id: None,
                    },
                )
                .await;
            if let Err(error) = result {
                let recovery = take_quarantined_native_broker_recovery();
                for item in &recovery {
                    if let NativeBrokerRecovery::Retirement(failure, _) = item {
                        eprintln!("native stage retirement failed: {}", failure.error);
                    }
                }
                panic!("local stop failed: {error:?}");
            }
        }
        let (_, response) = tokio::time::timeout(Duration::from_secs(90), &mut launch)
            .await
            .expect("execution did not settle")
            .unwrap();
        if cancel {
            assert_eq!(
                response["data"]["executeWorkflow"]["status"], "cancelled",
                "{response}"
            );
        } else {
            // NativeHostConfig sets a 60-second deadline after HTTP launch.
            // Allow a small clock/scheduling margin without accepting an early failure.
            assert!(
                launched_at.elapsed() >= Duration::from_secs(59),
                "execution ended before the configured deadline: {response}"
            );
            assert!(
                response.get("errors").is_some()
                    || response["data"]["executeWorkflow"]["status"] != "completed",
                "deadline unexpectedly succeeded: {response}"
            );
        }
        let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        let mut recovered = false;
        loop {
            for recovery in take_quarantined_native_broker_recovery() {
                match recovery {
                    NativeBrokerRecovery::Attempt(attempt_owner, _witness) => {
                        assert!(!journal.join(format!("released-{attempt}")).exists());
                        attempt_owner.remove_and_settle().unwrap();
                        attempt_owner.retire().unwrap();
                        recovered = true;
                    }
                    _ => panic!("unexpected recovery authority"),
                }
            }
            let remaining = engine_query(
                runtime,
                runner,
                &["ps", "-a", "--no-trunc", "--format", "{{.ID}}"],
            );
            if remaining.trim().is_empty()
                && names.iter().all(|name| !stage.join(name).exists())
                && journal.join(format!("released-{attempt}")).exists()
            {
                break;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "container or custody remains unresolved (recovered={recovered})"
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        // Release is valid only when the durable absence proof names this exact
        // engine container; retirement writes the release marker after that proof.
        for kind in ["absent", "released"] {
            let marker: Value = serde_json::from_slice(
                &fs::read(journal.join(format!("{kind}-{attempt}"))).unwrap(),
            )
            .unwrap();
            assert_eq!(marker["attempt"], attempt);
            assert_eq!(marker["container"], id);
            assert_eq!(marker["engine"], "service-fixture");
        }
        assert_eq!(native.fallback.load(Ordering::SeqCst), 0);
        assert_eq!(native.processes.load(Ordering::SeqCst), 0);
        principal.write_all(b"x").unwrap();
        let status = child.0.wait().unwrap();
        assert!(status.success());
    }
}
