#![forbid(unsafe_code)]

//! Host-provisioned container launcher. No production composition is enabled yet.
use super::{
    host::{PrivateWorkerLauncher, WorkerFailure, WorkerOutput, WorkerRequest},
    protocol,
};
use crate::workflow_ops::PrivateBackend;
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use noko_sandbox::{
    AdmissionPool, ContainerInventory, ContainerLimits, ContainerRegistry,
    DefaultContainerOverrides, HostPaths, NetworkPolicy, OciRunError, SandboxBackend,
    SandboxIpcProfile, SandboxPolicy, WorkflowContainer, run_workflow_container,
};
use noko_workflow::instance::sandbox::{Backend, Network, Sandbox};
use std::{
    future::Future,
    path::PathBuf,
    pin::Pin,
    sync::{Arc, Mutex},
    time::Instant,
};
use tokio_util::sync::CancellationToken;

// Failed cleanup is a process-wide fail-stop. Keep the container's pinned mounts
// for the rest of this process, even if its launcher and caller are dropped.
static UNVERIFIED: Mutex<Vec<OciRunError>> = Mutex::new(Vec::new());

pub(super) struct ContainerLauncher {
    backend: Arc<dyn PrivateBackend>,
    sandbox: Sandbox,
    executable: PathBuf,
    confined: Arc<dyn Confined>,
    pool: Arc<AdmissionPool>,
    weight: u8,
    capabilities: Vec<protocol::Capability>,
}

trait Confined: Send + Sync {
    fn run(
        &self,
        command: CommandSpec,
        token: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, OciRunError>> + Send + '_>>;
}
struct Oci {
    decision: noko_sandbox::ResolvedContainer,
    policy: SandboxPolicy,
    host: HostPaths,
    limits: ContainerLimits,
    runner: Arc<dyn ProcessRunner>,
}
impl Confined for Oci {
    fn run(
        &self,
        command: CommandSpec,
        token: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, OciRunError>> + Send + '_>> {
        Box::pin(async move {
            run_workflow_container(
                &WorkflowContainer::Resolved(self.decision.clone()),
                &self.policy,
                &self.host,
                self.limits,
                command,
                self.runner.as_ref(),
                token,
            )
            .await
        })
    }
}

impl ContainerLauncher {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        backend: Arc<dyn PrivateBackend>,
        sandbox: Sandbox,
        registry: &ContainerRegistry,
        overrides: &DefaultContainerOverrides,
        inventory: &ContainerInventory,
        policy: SandboxPolicy,
        host: HostPaths,
        limits: ContainerLimits,
        executable: PathBuf,
        runner: Arc<dyn ProcessRunner>,
        pool: Arc<AdmissionPool>,
        weight: u8,
        capabilities: Vec<protocol::Capability>,
    ) -> Result<Self, WorkerFailure> {
        // This first adapter deliberately accepts only the narrow no-host-mount
        // profile; no caller-provided authority is silently widened.
        if !protocol::valid_capabilities(&capabilities)
            || weight == 0
            || sandbox.backend != Backend::Container
            || !sandbox.ephemeral_home
            || sandbox.network_policy != Network::Denied
            || sandbox.admission.is_some()
            || !sandbox.read_paths.is_empty()
            || !sandbox.write_paths.is_empty()
            || !sandbox.credential_paths.is_empty()
            || !sandbox.credentials.is_empty()
            || !sandbox.environment.is_empty()
            || sandbox
                .container
                .as_ref()
                .is_some_and(|c| c.network_policy != Network::Denied || !c.mounts.is_empty())
            || policy.backend != SandboxBackend::Container
            || policy.ipc != SandboxIpcProfile::GeneralCommand
            || policy.network != NetworkPolicy::Denied
            || !policy.read_paths.is_empty()
            || !policy.write_paths.is_empty()
            || !policy.credential_paths.is_empty()
            || !policy.environment.is_empty()
            || !executable.is_absolute()
            || executable.components().any(|c| {
                !matches!(
                    c,
                    std::path::Component::RootDir | std::path::Component::Normal(_)
                )
            })
        {
            return Err(WorkerFailure::Transport);
        }
        let decision = match registry.resolve_workflow_sandbox(&sandbox, overrides, inventory) {
            Ok(Some(WorkflowContainer::Resolved(value))) => value,
            _ => return Err(WorkerFailure::Transport),
        };
        Ok(Self {
            backend,
            sandbox,
            executable,
            confined: Arc::new(Oci {
                decision,
                policy,
                host,
                limits,
                runner,
            }),
            pool,
            weight,
            capabilities,
        })
    }
}

struct CancelOnDrop(CancellationToken);
impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

impl PrivateWorkerLauncher for ContainerLauncher {
    fn launch<'a>(
        &'a self,
        backend: &'a dyn PrivateBackend,
        sandbox: &'a Sandbox,
        request: WorkerRequest,
        deadline: Instant,
    ) -> Pin<Box<dyn Future<Output = Result<WorkerOutput, WorkerFailure>> + Send + 'a>> {
        Box::pin(async move {
            if !std::ptr::eq(backend, self.backend.as_ref()) || sandbox != &self.sandbox {
                return Err(WorkerFailure::Transport);
            }
            let command =
                protocol::command(&self.executable, &request, deadline, &self.capabilities)?;
            let expected_model = request.plan.workflow_id.clone();
            let capabilities = self.capabilities.clone();
            let confined = self.confined.clone();
            let token = CancellationToken::new();
            let guard = CancelOnDrop(token.clone());
            // The independent thread owns the runtime and the armed admission lease.
            // The caller runtime may disappear without dropping an active OCI future.
            let pool = self.pool.clone();
            let weight = self.weight;
            let (sender, receiver) = tokio::sync::oneshot::channel();
            let worker_token = token.clone();
            std::thread::Builder::new()
                .name("private-workflow-custody".into())
                .spawn(move || {
                    let result = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                        .map_err(|_| WorkerFailure::Transport)
                        .and_then(|runtime| {
                            runtime.block_on(async move {
                                let mut lease = pool
                                    .acquire(weight, deadline.into(), &worker_token)
                                    .await
                                    .map_err(|_| WorkerFailure::Transport)?;
                                if !UNVERIFIED
                                    .lock()
                                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                                    .is_empty()
                                {
                                    return Err(WorkerFailure::Transport);
                                }
                                lease
                                    .arm_fail_stop()
                                    .map_err(|_| WorkerFailure::Transport)?;
                                let result = confined.run(command, worker_token).await;
                                match result {
                                    #[cfg(unix)]
                                    Err(error @ OciRunError::Unverified(_)) => {
                                        UNVERIFIED
                                            .lock()
                                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                                            .push(error);
                                        Err(WorkerFailure::Transport)
                                    }
                                    other => {
                                        lease
                                            .confirm_stopped(
                                                noko_procrun::ShutdownProof::ConfirmedStopped,
                                            )
                                            .map_err(|_| WorkerFailure::Transport)?;
                                        match other {
                                            Ok(result) => protocol::reply(
                                                &result,
                                                &expected_model,
                                                &capabilities,
                                            ),
                                            Err(OciRunError::Process(ProcrunError::Timeout)) => {
                                                Err(WorkerFailure::Timeout)
                                            }
                                            Err(_) => Err(WorkerFailure::Transport),
                                        }
                                    }
                                }
                            })
                        });
                    let _ = sender.send(result);
                })
                .map_err(|_| WorkerFailure::Transport)?;
            let result = tokio::select! {
                value = receiver => value.unwrap_or(Err(WorkerFailure::Transport)),
                () = tokio::time::sleep_until(deadline.into()) => {
                    token.cancel();
                    return Err(WorkerFailure::Timeout);
                }
            };
            drop(guard);
            result
        })
    }
}

#[cfg(test)]
pub(super) fn synthetic_launcher(
    backend: Arc<dyn PrivateBackend>,
    sandbox: Sandbox,
    pool: Arc<AdmissionPool>,
    calls: Arc<std::sync::atomic::AtomicUsize>,
    block: Arc<std::sync::atomic::AtomicBool>,
    started: Arc<tokio::sync::Notify>,
    stopped: Arc<tokio::sync::Notify>,
) -> ContainerLauncher {
    struct Synthetic {
        calls: Arc<std::sync::atomic::AtomicUsize>,
        block: Arc<std::sync::atomic::AtomicBool>,
        started: Arc<tokio::sync::Notify>,
        stopped: Arc<tokio::sync::Notify>,
    }
    impl Confined for Synthetic {
        fn run(
            &self,
            _: CommandSpec,
            token: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, OciRunError>> + Send + '_>> {
            Box::pin(async move {
                self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                if self.block.load(std::sync::atomic::Ordering::SeqCst) {
                    self.started.notify_one();
                    token.cancelled().await;
                    self.stopped.notify_one();
                    return Err(OciRunError::Process(ProcrunError::Cancelled));
                }
                Ok(RunResult {
                    stdout: serde_json::to_vec(&serde_json::json!({
                        "version":3,"capabilities":[{"backend":"synthetic","model":"test"}],
                        "kind":"result","output":{"provider":"noko","model":"child",
                        "promptText":"","completionPassed":true,"payload":{"ok":true}}
                    }))
                    .unwrap(),
                    ..RunResult::default()
                })
            })
        }
    }
    ContainerLauncher {
        backend,
        sandbox,
        executable: "/opt/fixture/noko".into(),
        confined: Arc::new(Synthetic {
            calls,
            block,
            started,
            stopped,
        }),
        pool,
        weight: 1,
        capabilities: vec![protocol::Capability {
            backend: "synthetic".into(),
            model: "test".into(),
        }],
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::collections::BTreeMap;

    struct BackendMarker;
    impl PrivateBackend for BackendMarker {}
    struct Fake {
        seen: Mutex<Vec<CommandSpec>>,
        stdout: Vec<u8>,
        wait_for_cancel: bool,
        panic_on_cancel: bool,
        started: tokio::sync::Notify,
        stopped: tokio::sync::Notify,
        _dir: tempfile::TempDir,
    }
    impl Confined for Fake {
        fn run(
            &self,
            command: CommandSpec,
            token: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, OciRunError>> + Send + '_>> {
            Box::pin(async move {
                self.seen.lock().unwrap().push(command);
                self.started.notify_one();
                if self.wait_for_cancel {
                    token.cancelled().await;
                    self.stopped.notify_one();
                    assert!(!self.panic_on_cancel, "synthetic unknown shutdown");
                    return Err(OciRunError::Process(ProcrunError::Cancelled));
                }
                Ok(RunResult {
                    stdout: self.stdout.clone(),
                    ..RunResult::default()
                })
            })
        }
    }
    fn request() -> WorkerRequest {
        WorkerRequest {
            version: 2,
            plan: super::super::plan::Plan::parse(
                json!({"workflowId":"child","outputSchema":{"type":"object"}}),
            )
            .unwrap(),
            environment: BTreeMap::new(),
            credentials: BTreeMap::new(),
        }
    }
    fn setup(
        stdout: Vec<u8>,
        wait_for_cancel: bool,
    ) -> (
        ContainerLauncher,
        Arc<dyn PrivateBackend>,
        Sandbox,
        Arc<Fake>,
    ) {
        let sandbox: Sandbox =
            serde_json::from_value(json!({"backend":"container","ephemeralHome":true})).unwrap();
        let backend: Arc<dyn PrivateBackend> = Arc::new(BackendMarker);
        let fake = Arc::new(Fake {
            seen: Mutex::new(Vec::new()),
            stdout,
            wait_for_cancel,
            panic_on_cancel: false,
            started: tokio::sync::Notify::new(),
            stopped: tokio::sync::Notify::new(),
            _dir: tempfile::tempdir().unwrap(),
        });
        let launcher = ContainerLauncher {
            backend: backend.clone(),
            sandbox: sandbox.clone(),
            executable: "/opt/noko/noko".into(),
            confined: fake.clone(),
            pool: Arc::new(
                AdmissionPool::new(
                    fake._dir.path(),
                    1,
                    std::time::Duration::from_secs(1),
                    std::time::Duration::ZERO,
                )
                .unwrap(),
            ),
            weight: 1,
            capabilities: vec![protocol::Capability {
                backend: "synthetic".into(),
                model: "test".into(),
            }],
        };
        (launcher, backend, sandbox, fake)
    }
    #[tokio::test]
    async fn synthetic_confined_launch_and_failure() {
        let response = json!({"version":3,"capabilities":[{"backend":"synthetic","model":"test"}],"kind":"result","output":{"provider":"noko","model":"child","promptText":"","completionPassed":true,"payload":{"ok":true}}});
        let (launcher, backend, sandbox, fake) =
            setup(serde_json::to_vec(&response).unwrap(), false);
        let output = launcher
            .launch(
                backend.as_ref(),
                &sandbox,
                request(),
                Instant::now() + std::time::Duration::from_secs(5),
            )
            .await
            .unwrap();
        assert_eq!(output.root_output, json!({"ok":true}));
        {
            let seen = fake.seen.lock().unwrap();
            assert_eq!(seen[0].args, ["__noko-private-workflow-worker"]);
            assert!(!seen[0].inherit_env);
            let body: serde_json::Value =
                serde_json::from_slice(seen[0].stdin.as_ref().unwrap()).unwrap();
            assert_eq!(body["plan"]["workflowId"], "child");
            assert_eq!(body["credentials"], json!([]));
        }
        let (launcher, backend, sandbox, _) = setup(b"bad\n".to_vec(), false);
        assert!(matches!(
            launcher
                .launch(
                    backend.as_ref(),
                    &sandbox,
                    request(),
                    Instant::now() + std::time::Duration::from_secs(5)
                )
                .await,
            Err(WorkerFailure::InvalidOutput)
        ));
    }
    #[tokio::test]
    async fn dropped_caller_cancels_owned_confined_run() {
        let (launcher, backend, sandbox, fake) = setup(Vec::new(), true);
        let mut future = launcher.launch(
            backend.as_ref(),
            &sandbox,
            request(),
            Instant::now() + std::time::Duration::from_secs(5),
        );
        tokio::select! { () = fake.started.notified() => {}, result = &mut future => panic!("unexpected completion: {}", result.is_ok()) }
        drop(future);
        tokio::time::timeout(std::time::Duration::from_secs(2), fake.stopped.notified())
            .await
            .unwrap();
    }
    #[tokio::test]
    async fn deadline_cancels_and_returns_bounded() {
        let (launcher, backend, sandbox, fake) = setup(Vec::new(), true);
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(2),
            launcher.launch(
                backend.as_ref(),
                &sandbox,
                request(),
                Instant::now() + std::time::Duration::from_millis(100),
            ),
        )
        .await
        .unwrap();
        assert!(matches!(result, Err(WorkerFailure::Timeout)));
        tokio::time::timeout(std::time::Duration::from_secs(2), fake.stopped.notified())
            .await
            .unwrap();
    }

    #[tokio::test]
    async fn panic_leaves_durable_pool_fenced() {
        let (mut launcher, backend, sandbox, fake) = setup(Vec::new(), true);
        // Install an independent fake so panic does not depend on the caller runtime.
        let panic_fake = Arc::new(Fake {
            seen: Mutex::new(Vec::new()),
            stdout: Vec::new(),
            wait_for_cancel: true,
            panic_on_cancel: true,
            started: tokio::sync::Notify::new(),
            stopped: tokio::sync::Notify::new(),
            _dir: tempfile::tempdir().unwrap(),
        });
        launcher.confined = panic_fake.clone();
        let mut future = launcher.launch(
            backend.as_ref(),
            &sandbox,
            request(),
            Instant::now() + std::time::Duration::from_secs(5),
        );
        tokio::select! { () = panic_fake.started.notified() => {}, _ = &mut future => panic!("unexpected completion") }
        drop(future);
        tokio::time::timeout(
            std::time::Duration::from_secs(2),
            panic_fake.stopped.notified(),
        )
        .await
        .unwrap();
        // Wait until the independent owner has unwound and released its lock.
        let result = launcher
            .pool
            .acquire(
                1,
                (Instant::now() + std::time::Duration::from_secs(2)).into(),
                &CancellationToken::new(),
            )
            .await;
        assert!(result.is_err());
        drop(fake);
    }
    #[test]
    fn caller_runtime_shutdown_keeps_custody_until_cancelled() {
        let (launcher, backend, sandbox, fake) = setup(Vec::new(), true);
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        runtime.block_on(async {
            let started = fake.started.notified();
            tokio::spawn(async move {
                let _ = launcher
                    .launch(
                        backend.as_ref(),
                        &sandbox,
                        request(),
                        Instant::now() + std::time::Duration::from_secs(5),
                    )
                    .await;
            });
            tokio::time::timeout(std::time::Duration::from_secs(2), started)
                .await
                .unwrap();
        });
        drop(runtime);
        let observer = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        observer.block_on(async {
            tokio::time::timeout(std::time::Duration::from_secs(2), fake.stopped.notified())
                .await
                .unwrap();
        });
    }
}
