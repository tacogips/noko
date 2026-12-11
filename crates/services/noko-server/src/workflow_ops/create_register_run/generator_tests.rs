use super::*;
use noko_procrun::{
    CommandSpec, ProcessReport, ProcessRunner, ProcrunError, RunResult, ShutdownProof,
};
use noko_sandbox::{
    AdmissionPool, ContainerLimits, HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile,
    SandboxPolicy,
};
use std::{
    collections::HashMap,
    future::Future,
    pin::Pin,
    sync::atomic::{AtomicUsize, Ordering},
    time::SystemTime,
};

struct Synthetic {
    proof: ShutdownProof,
    cancel: bool,
    calls: Arc<AtomicUsize>,
}
impl ProcessRunner for Synthetic {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        unreachable!()
    }
    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        assert!(!spec.inherit_env);
        assert!(spec.deadline.is_some());
        Box::pin(async move {
            if self.cancel {
                cancel.cancelled().await;
            }
            ProcessReport { result: Ok(RunResult { stdout: br#"{"id":"example","nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"}]}"#.to_vec(), exit_code: 0, ..RunResult::default() }), shutdown: self.proof, owner: None }
        })
    }
}
fn identity() -> PluginExecutionIdentity {
    PluginExecutionIdentity {
        workflow_execution_id: noko_session::SessionId::new("session").unwrap(),
        step_execution_id: noko_session::ExecutionId::new("execution").unwrap(),
        attempt: std::num::NonZeroU32::new(1).unwrap(),
        predecessors: vec![],
    }
}
fn fixture(root: &std::path::Path, runner: Arc<dyn ProcessRunner>) -> NativeGenerator {
    use std::os::unix::fs::PermissionsExt;
    let root = root.canonicalize().unwrap();
    let paths: Vec<_> = ["app", "owner", "state", "work"]
        .iter()
        .map(|p| {
            let p = root.join(p);
            std::fs::create_dir(&p).unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o700)).unwrap();
            p
        })
        .collect();
    let pool = Arc::new(
        AdmissionPool::new(
            &root.join("pool"),
            1,
            Duration::from_secs(2),
            Duration::ZERO,
        )
        .unwrap(),
    );
    NativeGenerator {
        backend: "trusted".into(),
        model: "model".into(),
        config: Arc::new(move || NativeHostConfig {
            command: Arc::new(|| CommandSpec::new("/bin/cat")),
            policy: SandboxPolicy {
                backend: SandboxBackend::Seatbelt,
                ipc: SandboxIpcProfile::GeneralCommand,
                network: NetworkPolicy::Denied,
                working_dir: paths[3].clone(),
                read_paths: vec![],
                write_paths: vec![],
                deny_write_paths: Vec::new(),
                credential_paths: vec![],
                environment: HashMap::new(),
            },
            host: HostPaths {
                app_root: paths[0].clone(),
                owner_home: paths[1].clone(),
                state_dir: paths[2].clone(),
            },
            container: None,
            container_limits: ContainerLimits::default(),
            pool: pool.clone(),
            weight: 1,
            timeout: Duration::from_secs(2),
            runner: runner.clone(),
            redactor: noko_redact::Redactor::new(),
            progress_event: Arc::new(|| ObservedBackendEvent {
                kind: String::new(),
                is_heartbeat: false,
                backend_session_id: None,
                streamed_text_delta: None,
                payload: serde_json::Value::Null,
                observed_at: SystemTime::now().into(),
            }),
            lifecycle: Arc::new(NativeLifecycle::default()),
        }),
    }
}
#[tokio::test]
async fn supervised_success_and_denial() {
    let root = tempfile::tempdir().unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let generator = fixture(
        root.path(),
        Arc::new(Synthetic {
            proof: ShutdownProof::ConfirmedStopped,
            cancel: false,
            calls: calls.clone(),
        }),
    );
    let id = identity();
    let output = generator
        .generate(
            "example",
            "make workflow",
            "trusted",
            "model",
            &id,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&output).unwrap()["id"],
        "example"
    );
    assert!(
        generator
            .generate(
                "example",
                "make workflow",
                "other",
                "model",
                &id,
                CancellationToken::new()
            )
            .await
            .is_err()
    );
    assert_eq!(calls.load(Ordering::SeqCst), 1);
}
#[tokio::test]
async fn cancellation_with_unverified_shutdown_fails_closed() {
    let root = tempfile::tempdir().unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let generator = fixture(
        root.path(),
        Arc::new(Synthetic {
            proof: ShutdownProof::Unverified,
            cancel: true,
            calls: calls.clone(),
        }),
    );
    let id = identity();
    let cancel = CancellationToken::new();
    let run = generator.generate("example", "prompt", "trusted", "model", &id, cancel.clone());
    tokio::pin!(run);
    tokio::select! { result = &mut run => panic!("unexpected completion: {result:?}"), () = tokio::time::sleep(Duration::from_millis(50)) => {} }
    cancel.cancel();
    assert!(run.await.is_err());
    assert_eq!(calls.load(Ordering::SeqCst), 1);
}

struct Noncooperative(Arc<AtomicUsize>);
impl ProcessRunner for Noncooperative {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        unreachable!()
    }
    fn run_with_shutdown<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(std::future::pending())
    }
}

#[tokio::test]
async fn noncooperative_generator_has_bounded_cancellation() {
    let root = tempfile::tempdir().unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let generator = fixture(root.path(), Arc::new(Noncooperative(calls.clone())));
    let id = identity();
    let cancel = CancellationToken::new();
    let run = generator.generate("example", "prompt", "trusted", "model", &id, cancel.clone());
    tokio::pin!(run);
    tokio::select! {
        result = &mut run => panic!("unexpected completion: {result:?}"),
        () = async { while calls.load(Ordering::SeqCst) == 0 { tokio::task::yield_now().await; } } => {}
    }
    cancel.cancel();
    assert!(
        tokio::time::timeout(Duration::from_secs(4), run)
            .await
            .unwrap()
            .is_err()
    );
    assert!(
        generator
            .generate(
                "example",
                "retry",
                "trusted",
                "model",
                &id,
                CancellationToken::new()
            )
            .await
            .is_err()
    );
    assert_eq!(calls.load(Ordering::SeqCst), 1);
}
