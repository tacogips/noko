#![forbid(unsafe_code)]

//! Container runner and fail-stop custody for media admission.
use noko_procrun::{ProcessRunner, RunResult};
use noko_sandbox::{
    HostPaths, OciRunError, ToolContainerProfile, ToolInvocation, UnverifiedContainer,
};
use std::{
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;

type RunFuture<'a> = Pin<Box<dyn Future<Output = Result<RunResult, OciRunError>> + Send + 'a>>;

pub(in crate::builtin_execution) trait MediaContainerRunner:
    Send + Sync
{
    fn run(&self, invocation: ToolInvocation, cancel: CancellationToken) -> RunFuture<'_>;
    fn inspect(
        &self,
        _cancel: CancellationToken,
        _deadline: std::time::SystemTime,
    ) -> Pin<Box<dyn Future<Output = Result<String, OciRunError>> + Send + '_>> {
        Box::pin(async { Err(OciRunError::Cleanup) })
    }
    fn run_weighted(
        &self,
        invocation: ToolInvocation,
        cancel: CancellationToken,
        _weight: u8,
    ) -> RunFuture<'_> {
        self.run(invocation, cancel)
    }
    fn register(&self) -> Result<Option<ActiveGuard>, OciRunError> {
        Ok(None)
    }
}

pub(in crate::builtin_execution) struct OciMediaRunner {
    pub profile: ToolContainerProfile,
    pub host: HostPaths,
    pub runner: Arc<dyn ProcessRunner>,
}

impl OciMediaRunner {
    pub fn new(grant: &super::MediaToolGrant, runner: Arc<dyn ProcessRunner>) -> Self {
        Self {
            profile: grant.profile.clone(),
            host: grant.host.clone(),
            runner,
        }
    }
}

impl MediaContainerRunner for OciMediaRunner {
    fn inspect(
        &self,
        cancel: CancellationToken,
        deadline: std::time::SystemTime,
    ) -> Pin<Box<dyn Future<Output = Result<String, OciRunError>> + Send + '_>> {
        Box::pin(noko_sandbox::inspect_tool_container(
            &self.profile,
            &self.host,
            self.runner.as_ref(),
            cancel,
            deadline,
        ))
    }
    fn run(&self, invocation: ToolInvocation, cancel: CancellationToken) -> RunFuture<'_> {
        Box::pin(noko_sandbox::run_tool_container(
            &self.profile,
            &self.host,
            invocation,
            self.runner.as_ref(),
            cancel,
        ))
    }
}

/// Tracks container operations independently of caller future lifetimes.
#[derive(Default)]
pub(in crate::builtin_execution) struct ContainerLifecycle {
    active: std::sync::atomic::AtomicUsize,
    fenced: std::sync::atomic::AtomicBool,
}
impl ContainerLifecycle {
    pub fn teardown_verified(&self) -> bool {
        use std::sync::atomic::Ordering;
        self.active.load(Ordering::SeqCst) == 0 && !self.fenced.load(Ordering::SeqCst)
    }
}

pub(in crate::builtin_execution) struct AdmittedMediaRunner {
    pub inner: Arc<dyn MediaContainerRunner>,
    pub pool: Arc<noko_sandbox::AdmissionPool>,
    pub lifecycle: Arc<ContainerLifecycle>,
}
pub(in crate::builtin_execution) struct ActiveGuard(Arc<ContainerLifecycle>, bool);
impl Drop for ActiveGuard {
    fn drop(&mut self) {
        use std::sync::atomic::Ordering;
        if self.1 {
            self.0.fenced.store(true, Ordering::SeqCst);
        }
        self.0.active.fetch_sub(1, Ordering::SeqCst);
    }
}
impl MediaContainerRunner for AdmittedMediaRunner {
    fn inspect(
        &self,
        cancel: CancellationToken,
        deadline: std::time::SystemTime,
    ) -> Pin<Box<dyn Future<Output = Result<String, OciRunError>> + Send + '_>> {
        self.inner.inspect(cancel, deadline)
    }
    fn register(&self) -> Result<Option<ActiveGuard>, OciRunError> {
        use std::sync::atomic::Ordering;
        if self.lifecycle.fenced.load(Ordering::SeqCst) {
            return Err(OciRunError::Cleanup);
        }
        self.lifecycle.active.fetch_add(1, Ordering::SeqCst);
        Ok(Some(ActiveGuard(self.lifecycle.clone(), true)))
    }
    fn run(&self, invocation: ToolInvocation, cancel: CancellationToken) -> RunFuture<'_> {
        self.run_weighted(invocation, cancel, 1)
    }
    fn run_weighted(
        &self,
        invocation: ToolInvocation,
        cancel: CancellationToken,
        weight: u8,
    ) -> RunFuture<'_> {
        Box::pin(async move {
            use std::sync::atomic::Ordering;
            if self.lifecycle.fenced.load(Ordering::SeqCst) {
                return Err(OciRunError::Cleanup);
            }
            self.lifecycle.active.fetch_add(1, Ordering::SeqCst);
            let mut guard = ActiveGuard(self.lifecycle.clone(), false);
            let remaining = invocation
                .deadline
                .duration_since(std::time::SystemTime::now())
                .map_err(|_| OciRunError::Cleanup)?;
            let deadline = tokio::time::Instant::now()
                .checked_add(remaining)
                .ok_or(OciRunError::Cleanup)?;
            let mut lease = self
                .pool
                .acquire(weight, deadline, &cancel)
                .await
                .map_err(|_| OciRunError::Cleanup)?;
            guard.1 = true;
            lease.arm_fail_stop().map_err(|_| OciRunError::Cleanup)?;
            let result = self.inner.run(invocation, cancel).await;
            if !matches!(result, Err(OciRunError::Unverified(_)))
                && lease
                    .confirm_stopped(noko_procrun::ShutdownProof::ConfirmedStopped)
                    .is_ok()
            {
                guard.1 = false;
            }
            result
        })
    }
}

fn retain<T>(
    list: &Mutex<Vec<(T, Arc<dyn Send + Sync>)>>,
    owner: T,
    custody: Arc<dyn Send + Sync>,
) {
    list.lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .push((owner, custody));
}

static UNVERIFIED: Mutex<Vec<(UnverifiedContainer, Arc<dyn Send + Sync>)>> = Mutex::new(Vec::new());

async fn run_retaining<T, E, F, Fut>(
    list: &Mutex<Vec<(T, Arc<dyn Send + Sync>)>>,
    custody: Arc<dyn Send + Sync>,
    run: F,
    classify: impl FnOnce(E) -> Result<T, E>,
    cleanup: impl FnOnce() -> E,
) -> Result<RunResult, E>
where
    F: FnOnce() -> Fut,
    Fut: Future<Output = Result<RunResult, E>>,
{
    if !list
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .is_empty()
    {
        return Err(cleanup());
    }
    match run().await {
        Ok(result) => Ok(result),
        Err(error) => match classify(error) {
            Ok(owner) => {
                retain(list, owner, custody);
                Err(cleanup())
            }
            Err(error) => Err(error),
        },
    }
}

static ABANDONED_CUSTODY: Mutex<Vec<Arc<dyn Send + Sync>>> = Mutex::new(Vec::new());
struct CustodyGuard(Option<Arc<dyn Send + Sync>>);
impl Drop for CustodyGuard {
    fn drop(&mut self) {
        if let Some(custody) = self.0.take() {
            ABANDONED_CUSTODY
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .push(custody);
        }
    }
}
struct CancelOnDrop(Option<CancellationToken>);
impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        if let Some(cancel) = &self.0 {
            cancel.cancel();
        }
    }
}

fn classify_unverified(error: OciRunError) -> Result<UnverifiedContainer, OciRunError> {
    match error {
        OciRunError::Unverified(owner) => Ok(owner),
        error => Err(error),
    }
}

pub(super) async fn run_with_custody(
    runner: Arc<dyn MediaContainerRunner>,
    invocation: ToolInvocation,
    cancel: CancellationToken,
    custody: Arc<dyn Send + Sync>,
) -> Result<RunResult, OciRunError> {
    run_with_custody_weighted(runner, invocation, cancel, custody, 1).await
}

pub(super) async fn run_with_custody_weighted(
    runner: Arc<dyn MediaContainerRunner>,
    invocation: ToolInvocation,
    cancel: CancellationToken,
    custody: Arc<dyn Send + Sync>,
    weight: u8,
) -> Result<RunResult, OciRunError> {
    let registration = runner.register()?;
    let cancellation = cancel;
    let mut guard = CancelOnDrop(Some(cancellation.clone()));
    let custody_guard = CustodyGuard(Some(custody.clone()));
    let task = tokio::spawn(async move {
        let mut registration = registration;
        let mut custody_guard = custody_guard;
        let result = run_retaining(
            &UNVERIFIED,
            custody,
            || runner.run_weighted(invocation, cancellation, weight),
            classify_unverified,
            || OciRunError::Cleanup,
        )
        .await;
        custody_guard.0 = None;
        if let Some(registration) = &mut registration {
            registration.1 = false;
        }
        result
    });
    let result = task.await.unwrap_or(Err(OciRunError::Cleanup));
    guard.0 = None;
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn unverified_container_retains_stage_custody() {
        let list = Mutex::new(Vec::new());
        let owner = Arc::new(());
        let stage = Arc::new(());
        let owner_weak = Arc::downgrade(&owner);
        let stage_weak = Arc::downgrade(&stage);
        let result =
            run_retaining(&list, stage, || async { Err(owner) }, Ok, || Arc::new(())).await;
        assert!(result.is_err());
        assert!(owner_weak.upgrade().is_some());
        assert!(stage_weak.upgrade().is_some());
        let calls = std::sync::atomic::AtomicUsize::new(0);
        let result = run_retaining(
            &list,
            Arc::new(()),
            || async {
                calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(RunResult::default())
            },
            Ok,
            || Arc::new(()),
        )
        .await;
        assert!(result.is_err());
        assert_eq!(calls.load(std::sync::atomic::Ordering::SeqCst), 0);
        drop(list);
        assert!(owner_weak.upgrade().is_none());
        assert!(stage_weak.upgrade().is_none());
    }
    #[tokio::test]
    async fn ordinary_admission_failure_does_not_retain_custody() {
        let list: Mutex<Vec<((), Arc<dyn Send + Sync>)>> = Mutex::new(Vec::new());
        let custody = Arc::new(());
        let weak = Arc::downgrade(&custody);
        let result = run_retaining(
            &list,
            custody,
            || async { Err(OciRunError::Cleanup) },
            |_| Err(OciRunError::Cleanup),
            || OciRunError::Cleanup,
        )
        .await;
        assert!(result.is_err());
        assert!(weak.upgrade().is_none());
        assert!(list.lock().unwrap().is_empty());
        assert!(classify_unverified(OciRunError::Cleanup).is_err());
    }
    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn real_unverified_error_retains_stage_custody() {
        use std::os::unix::fs::MetadataExt;
        struct FailedRemoval(std::path::PathBuf);
        impl ProcessRunner for FailedRemoval {
            fn run<'a>(
                &'a self,
                spec: noko_procrun::CommandSpec,
                _: CancellationToken,
            ) -> Pin<
                Box<dyn Future<Output = Result<RunResult, noko_procrun::ProcrunError>> + Send + 'a>,
            > {
                Box::pin(async move {
                    match spec.args[2].as_str() {
                        "info" => Ok(RunResult {
                            stdout: format!("linux true true true true\n{}\n", self.0.display())
                                .into_bytes(),
                            ..RunResult::default()
                        }),
                        "image" => Ok(RunResult {
                            stdout: format!("sha256:{} linux 0\n", "a".repeat(64)).into_bytes(),
                            ..RunResult::default()
                        }),
                        "run" => Err(noko_procrun::ProcrunError::Cancelled),
                        "rm" => Ok(RunResult {
                            exit_code: 1,
                            ..RunResult::default()
                        }),
                        "container" => Ok(RunResult {
                            stdout: b"still-running\n".to_vec(),
                            ..RunResult::default()
                        }),
                        _ => panic!("unexpected OCI command"),
                    }
                })
            }
        }
        let temp = tempfile::tempdir_in("/tmp").unwrap();
        let root = temp.path().canonicalize().unwrap();
        let state = root.join("state");
        std::fs::create_dir(&state).unwrap();
        let input = root.join("input");
        std::fs::write(&input, b"synthetic").unwrap();
        let meta = std::fs::metadata(&input).unwrap();
        let digest = format!("sha256:{}", "a".repeat(64));
        let mut inventory = noko_sandbox::ContainerInventory::default();
        inventory
            .register(
                noko_sandbox::ContainerRuntime::Docker,
                "/usr/bin/true".into(),
                [digest.clone()],
            )
            .unwrap();
        let resolved = noko_sandbox::ContainerRegistry::default()
            .resolve(
                &noko_sandbox::ContainerSelection::Concrete(
                    noko_sandbox::ContainerTarget::Runtime {
                        runtime: noko_sandbox::ContainerRuntime::Docker,
                        image: Some(digest),
                        runner_path: Some("/usr/bin/true".into()),
                    },
                ),
                &noko_sandbox::DefaultContainerOverrides::default(),
                &inventory,
            )
            .unwrap();
        let profile = ToolContainerProfile::new(
            resolved,
            noko_sandbox::ContainerLimits {
                minimum_free_mib: 1,
                ..Default::default()
            },
        )
        .unwrap();
        let host = HostPaths {
            app_root: root.clone(),
            owner_home: root,
            state_dir: state.clone(),
        };
        let mut call = invocation();
        call.read_only_files = vec![(
            (
                input,
                noko_fsafe::Identity {
                    dev: meta.dev(),
                    ino: meta.ino(),
                },
            ),
            "/input/file".into(),
        )];
        let error = noko_sandbox::run_tool_container(
            &profile,
            &host,
            call,
            &FailedRemoval(state),
            CancellationToken::new(),
        )
        .await
        .unwrap_err();
        let owner = classify_unverified(error).expect("failed removal must classify as unverified");
        assert_eq!(owner.pinned_sources(), 1);
        let list = Mutex::new(Vec::new());
        let custody = Arc::new(());
        let weak = Arc::downgrade(&custody);
        let result = run_retaining(
            &list,
            custody,
            || async { Err(OciRunError::Unverified(owner)) },
            classify_unverified,
            || OciRunError::Cleanup,
        )
        .await;
        assert!(matches!(result, Err(OciRunError::Cleanup)));
        assert!(weak.upgrade().is_some());
        assert_eq!(list.lock().unwrap().len(), 1);
    }
    struct WaitingRunner {
        entered: tokio::sync::Notify,
        release: tokio::sync::Notify,
        calls: std::sync::atomic::AtomicUsize,
    }
    impl MediaContainerRunner for WaitingRunner {
        fn run(&self, _: ToolInvocation, _: CancellationToken) -> RunFuture<'_> {
            Box::pin(async move {
                self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                self.entered.notify_one();
                self.release.notified().await;
                Ok(RunResult::default())
            })
        }
    }
    struct CancelRunner {
        entered: tokio::sync::Notify,
        cancelled: tokio::sync::Notify,
    }
    impl MediaContainerRunner for CancelRunner {
        fn run(&self, _: ToolInvocation, cancel: CancellationToken) -> RunFuture<'_> {
            Box::pin(async move {
                self.entered.notify_one();
                cancel.cancelled().await;
                self.cancelled.notify_one();
                Err(OciRunError::Process(noko_procrun::ProcrunError::Cancelled))
            })
        }
    }
    #[tokio::test]
    async fn dropped_caller_cancels_container_and_verifies_shutdown() {
        let temp = tempfile::tempdir().unwrap();
        let pool = Arc::new(
            noko_sandbox::AdmissionPool::new(
                &temp.path().join("pool"),
                2,
                std::time::Duration::from_secs(5),
                std::time::Duration::ZERO,
            )
            .unwrap(),
        );
        let lifecycle = Arc::new(ContainerLifecycle::default());
        let inner = Arc::new(CancelRunner {
            entered: tokio::sync::Notify::new(),
            cancelled: tokio::sync::Notify::new(),
        });
        let runner: Arc<dyn MediaContainerRunner> = Arc::new(AdmittedMediaRunner {
            inner: inner.clone(),
            pool,
            lifecycle: lifecycle.clone(),
        });
        let task = tokio::spawn(run_with_custody(
            runner,
            invocation(),
            CancellationToken::new(),
            Arc::new(()),
        ));
        inner.entered.notified().await;
        assert!(!lifecycle.teardown_verified());
        task.abort();
        let _ = task.await;
        inner.cancelled.notified().await;
        tokio::time::timeout(std::time::Duration::from_secs(1), async {
            while !lifecycle.teardown_verified() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
    }
    fn invocation() -> ToolInvocation {
        ToolInvocation {
            program: "/usr/bin/ffmpeg".into(),
            args: vec![],
            read_only_files: vec![],
            stdout_limit: 1,
            stderr_limit: 1,
            deadline: std::time::SystemTime::now() + std::time::Duration::from_secs(10),
        }
    }
    #[tokio::test]
    async fn admission_bounds_containers_and_dropped_future_keeps_custody() {
        use std::sync::atomic::Ordering;
        let temp = tempfile::tempdir().unwrap();
        let pool = Arc::new(
            noko_sandbox::AdmissionPool::new(
                &temp.path().join("pool"),
                1,
                std::time::Duration::from_secs(5),
                std::time::Duration::ZERO,
            )
            .unwrap(),
        );
        let lifecycle = Arc::new(ContainerLifecycle::default());
        let inner = Arc::new(WaitingRunner {
            entered: tokio::sync::Notify::new(),
            release: tokio::sync::Notify::new(),
            calls: std::sync::atomic::AtomicUsize::new(0),
        });
        let runner: Arc<dyn MediaContainerRunner> = Arc::new(AdmittedMediaRunner {
            inner: inner.clone(),
            pool,
            lifecycle: lifecycle.clone(),
        });
        let custody = Arc::new(());
        let weak = Arc::downgrade(&custody);
        let first = tokio::spawn(run_with_custody(
            runner.clone(),
            invocation(),
            CancellationToken::new(),
            custody,
        ));
        inner.entered.notified().await;
        assert!(!lifecycle.teardown_verified());
        let second = tokio::spawn(run_with_custody(
            runner,
            invocation(),
            CancellationToken::new(),
            Arc::new(()),
        ));
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert_eq!(inner.calls.load(Ordering::SeqCst), 1);
        first.abort();
        let _ = first.await;
        assert!(weak.upgrade().is_some());
        assert!(!lifecycle.teardown_verified());
        inner.release.notify_one();
        inner.entered.notified().await;
        assert_eq!(inner.calls.load(Ordering::SeqCst), 2);
        inner.release.notify_one();
        assert!(second.await.unwrap().is_ok());
        assert!(lifecycle.teardown_verified());
        assert!(weak.upgrade().is_none());
    }
}
