//! A caller whose steps run on native container routes. The engine is a fake
//! process runner. A bundle cannot author a container-sandboxed command, so that
//! node kind is covered with a trusted factory in noko-graphql.
#![cfg_attr(not(target_os = "macos"), allow(dead_code))]
use super::*;
use crate::composition::execution::host_overrides::FixtureImageProbe;

/// Answers the engine metadata probes, records every invocation and replies to
/// each guest launch with an empty JSON object.
#[derive(Default)]
struct Engine(Mutex<Vec<Vec<String>>>);

impl Engine {
    /// The invocations that started the authored guest command.
    fn guests(&self) -> usize {
        let calls = self.0.lock().unwrap();
        calls
            .iter()
            .filter(|args| args.iter().any(|arg| arg == "synthetic"))
            .count()
    }
}

impl noko_procrun::ProcessRunner for Engine {
    // The fake spawns nothing, so every shutdown is confirmed.
    fn run_with_shutdown<'a>(
        &'a self,
        spec: noko_procrun::CommandSpec,
        cancel: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = noko_procrun::ProcessReport> + Send + 'a>>
    {
        Box::pin(async move {
            noko_procrun::ProcessReport {
                result: self.run(spec, cancel).await,
                shutdown: noko_procrun::ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }

    fn run<'a>(
        &'a self,
        spec: noko_procrun::CommandSpec,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>,
                > + Send
                + 'a,
        >,
    > {
        self.0.lock().unwrap().push(spec.args.clone());
        let has = |word: &str| spec.args.iter().any(|arg| arg == word);
        let stdout = if has("info") {
            b"linux true true true true\n/var/lib/docker\n".to_vec()
        } else if has("inspect") {
            format!("sha256:{} linux 0\n", "a".repeat(64)).into_bytes()
        } else {
            b"{}\n".to_vec()
        };
        Box::pin(async {
            Ok(noko_procrun::RunResult {
                stdout,
                ..Default::default()
            })
        })
    }
}

/// A host with a fixture docker binary and default container selection.
fn container_host() -> Host {
    use std::os::unix::fs::PermissionsExt;
    let mut host = Host::new();
    let bin = host.root.join("bin");
    std::fs::create_dir(&bin).unwrap();
    let docker = bin.join("docker");
    std::fs::write(&docker, "#!/bin/sh\nexit 0\n").unwrap();
    std::fs::set_permissions(&docker, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut env = crate::composition::execution::resolve::test_support::isolated_config_env(
        &host.root,
        "[sandbox.default_container]\nruntime = \"docker\"\nimage = \"fixture:latest\"\n",
    );
    env.insert("PATH".into(), bin.to_string_lossy().into_owned());
    host.ctx = Composition::from_parts(
        host.ctx.parity_overrides.clone(),
        env,
        host.ctx.home.clone(),
        host.ctx.cwd.clone(),
        host.ctx.app_root.clone(),
        host.ctx.executable.clone(),
    );
    host
}

async fn native_execution(
    host: &Host,
    script: &Arc<Script>,
    engine: &Arc<Engine>,
) -> LocalExecution {
    host.execution_with(
        "xwf-native-caller",
        HostOverrides {
            agent_replacement: Some(script.clone()),
            native_test_runner: Some(engine.clone()),
            container_inventory_runner: Some(Arc::new(FixtureImageProbe)),
            ..Default::default()
        },
    )
    .await
}

// A selected Docker engine is admitted on macOS; Linux needs a host broker.
#[cfg(target_os = "macos")]
#[tokio::test]
async fn container_steps_run_in_a_caller_that_calls_a_workflow() {
    let host = container_host();
    let (script, engine) = (Arc::new(Script::default()), Arc::new(Engine::default()));
    let execution = native_execution(&host, &script, &engine).await;
    let id = SessionId::new(launch(&execution, "xwf-native-caller").await.unwrap()).unwrap();
    assert_eq!(script.steps(), ["work", "finish", "after"]);
    assert_eq!(engine.guests(), 2);
    let root = load(&execution, &id);
    assert_eq!(
        root.status,
        SessionStatus::Completed,
        "{:?}",
        root.executions
    );
    assert_eq!(root.executions.len(), 3);
}

// Recovery authenticates the native attempts of the caller from their routes.
#[cfg(target_os = "macos")]
#[tokio::test]
async fn resume_pins_the_call_of_a_container_step() {
    let host = container_host();
    let (script, engine) = (Arc::new(Script::default()), Arc::new(Engine::default()));
    let execution = native_execution(&host, &script, &engine).await;
    sql(
        &execution,
        "CREATE TRIGGER synthetic_crash BEFORE INSERT ON workflow_local_fanout_waves \
         BEGIN SELECT RAISE(ABORT, 'synthetic crash'); END;",
    );
    assert!(launch(&execution, "xwf-native-caller").await.is_err());
    let id = only_session(&execution, "xwf-native-caller");
    sql(&execution, "DROP TRIGGER synthetic_crash;");
    drop(execution);

    let execution = native_execution(&host, &script, &engine).await;
    let resumed = execution
        .resume(
            resume_input("xwf-native-caller", &id),
            LaunchControls::default(),
        )
        .await
        .unwrap_or_else(|rejection| panic!("{}", rejection.message));
    assert_eq!(resumed.status.as_deref(), Some("completed"));
    // Neither container step ran again.
    assert_eq!(engine.guests(), 2);
    assert_eq!(script.steps(), ["work", "finish", "after"]);
}
