use super::*;
use noko_procrun::{ProcessReport, ProcrunError, ShutdownProof, TerminationProfile};
use std::{future::Future, path::PathBuf, pin::Pin, sync::atomic::AtomicUsize, time::Duration};

#[derive(Clone, Copy)]
enum Mode {
    Success,
    Fail,
    Wait(ShutdownProof),
}
struct Fake {
    mode: Mode,
    started: Arc<tokio::sync::Notify>,
    calls: Arc<AtomicUsize>,
}
impl ProcessRunner for Fake {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async { Err(ProcrunError::Cancelled) })
    }
    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            assert!(!spec.inherit_env);
            assert_eq!(spec.stdin.as_deref(), Some(&b"input"[..]));
            assert_eq!(spec.env, [("TEST_KEY".into(), "test-value".into())]);
            assert!(matches!(
                spec.termination,
                TerminationProfile::KillGroupAlways
            ));
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.started.notify_one();
            match self.mode {
                Mode::Success => ProcessReport {
                    result: Ok(RunResult::default()),
                    shutdown: ShutdownProof::ConfirmedStopped,
                    owner: None,
                },
                Mode::Fail => ProcessReport {
                    result: Err(ProcrunError::Cancelled),
                    shutdown: ShutdownProof::ConfirmedStopped,
                    owner: None,
                },
                Mode::Wait(proof) => {
                    // Every fake runner terminates even if the bridge fails to cancel it.
                    let _ = tokio::time::timeout(Duration::from_secs(3), cancel.cancelled()).await;
                    ProcessReport {
                        result: Err(ProcrunError::Cancelled),
                        shutdown: proof,
                        owner: None,
                    }
                }
            }
        })
    }
}
struct Temp(PathBuf);
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
struct Held(Arc<AtomicUsize>);
impl Drop for Held {
    fn drop(&mut self) {
        self.0.fetch_add(1, Ordering::SeqCst);
    }
}
fn spec() -> CommandSpec {
    let mut spec = CommandSpec::new("/fake/git");
    spec.inherit_env = false;
    spec.stdin = Some(b"input".to_vec());
    spec.env.push(("TEST_KEY".into(), "test-value".into()));
    spec.termination = TerminationProfile::KillGroupAlways;
    spec
}
fn setup(
    mode: Mode,
) -> (
    GitProcessBridge,
    Temp,
    Arc<tokio::sync::Notify>,
    Arc<AtomicUsize>,
) {
    let path = std::env::temp_dir().join(format!("noko-git-bridge-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&path).unwrap();
    let started = Arc::new(tokio::sync::Notify::new());
    let calls = Arc::new(AtomicUsize::new(0));
    let pool = AdmissionPool::new(
        &path.join("pool"),
        1,
        Duration::from_secs(2),
        Duration::ZERO,
    )
    .unwrap();
    (
        GitProcessBridge {
            pool: Arc::new(pool),
            runner: Arc::new(Fake {
                started: started.clone(),
                calls: calls.clone(),
                mode,
            }),
            weight: 1,
            operations: Arc::new(Semaphore::new(1)),
        },
        Temp(path),
        started,
        calls,
    )
}
async fn started(notify: &tokio::sync::Notify) {
    tokio::time::timeout(Duration::from_secs(2), notify.notified())
        .await
        .unwrap();
}
async fn completed<T>(future: impl Future<Output = T>) -> T {
    tokio::time::timeout(Duration::from_secs(5), future)
        .await
        .unwrap()
}
fn call(run: &mut CommandCallback, retain: &mut CustodyCallback, held: Arc<AtomicUsize>) {
    retain(Arc::new(Held(held)));
    let _ = run(spec());
}
async fn success_and_failure() {
    for mode in [Mode::Success, Mode::Fail] {
        let (bridge, _temp, _, calls) = setup(mode);
        let drops = Arc::new(AtomicUsize::new(0));
        let held = drops.clone();
        let result = completed(bridge.execute(
            tokio::time::Instant::now() + Duration::from_secs(3),
            CancellationToken::new(),
            move |run, retain, _| {
                retain(Arc::new(Held(held)));
                let first = run(spec());
                let second = run(spec());
                (first.is_ok(), second.is_ok())
            },
        ))
        .await;
        match mode {
            Mode::Success => {
                assert_eq!(result.unwrap(), (true, true));
                assert_eq!(calls.load(Ordering::SeqCst), 2);
            }
            Mode::Fail => {
                assert!(result.is_err());
                assert_eq!(calls.load(Ordering::SeqCst), 1);
            }
            Mode::Wait(_) => unreachable!(),
        }
        assert_eq!(drops.load(Ordering::SeqCst), 1);
    }
}
#[tokio::test(flavor = "current_thread")]
async fn current_thread_success_and_sticky_failure() {
    success_and_failure().await;
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn multi_thread_success_and_sticky_failure() {
    success_and_failure().await;
}
async fn deadline_case() {
    let (bridge, _temp, notify, calls) = setup(Mode::Wait(ShutdownProof::ConfirmedStopped));
    let drops = Arc::new(AtomicUsize::new(0));
    let held = drops.clone();
    let task = tokio::spawn(async move {
        bridge
            .execute(
                tokio::time::Instant::now() + Duration::from_secs(2),
                CancellationToken::new(),
                move |run, retain, _| call(run, retain, held),
            )
            .await
    });
    started(&notify).await;
    assert!(completed(task).await.unwrap().is_err());
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(drops.load(Ordering::SeqCst), 1);
}
async fn cancellation_drop_cases() {
    for drop_task in [false, true] {
        let (bridge, _temp, notify, _) = setup(Mode::Wait(ShutdownProof::Unverified));
        let drops = Arc::new(AtomicUsize::new(0));
        let held = drops.clone();
        let operations = bridge.operations.clone();
        let token = CancellationToken::new();
        let trigger = token.clone();
        let task = tokio::spawn(async move {
            bridge
                .execute(
                    tokio::time::Instant::now() + Duration::from_secs(3),
                    token,
                    move |run, retain, _| call(run, retain, held),
                )
                .await
        });
        started(&notify).await;
        if drop_task {
            task.abort();
        } else {
            trigger.cancel();
        }
        let _ = completed(task).await;
        let permit = completed(operations.acquire()).await.unwrap();
        assert_eq!(drops.load(Ordering::SeqCst), 0);
        drop(permit);
    }
}

#[tokio::test(flavor = "current_thread")]
async fn current_thread_deadline_cancel_drop() {
    deadline_case().await;
    cancellation_drop_cases().await;
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn multi_thread_deadline_cancel_drop() {
    deadline_case().await;
    cancellation_drop_cases().await;
}
#[tokio::test(flavor = "current_thread")]
async fn concurrent_operation_is_bounded_and_env_is_checked() {
    let (bridge, _temp, notify, calls) = setup(Mode::Wait(ShutdownProof::ConfirmedStopped));
    let bridge = Arc::new(bridge);
    let active = bridge.clone();
    let token = CancellationToken::new();
    let cancel = token.clone();
    let task = tokio::spawn(async move {
        active
            .execute(
                tokio::time::Instant::now() + Duration::from_secs(3),
                token,
                move |run, retain, _| call(run, retain, Arc::new(AtomicUsize::new(0))),
            )
            .await
    });
    started(&notify).await;
    let refused = completed(bridge.execute(
        tokio::time::Instant::now() + Duration::from_millis(100),
        CancellationToken::new(),
        |_, _, _| (),
    ))
    .await;
    assert!(refused.is_err());
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    cancel.cancel();
    assert!(completed(task).await.unwrap().is_err());
    let refused = completed(bridge.execute(
        tokio::time::Instant::now() + Duration::from_secs(2),
        CancellationToken::new(),
        |run, retain, _| {
            retain(Arc::new(()));
            let mut invalid = spec();
            invalid.inherit_env = true;
            assert!(run(invalid).is_err());
            assert!(run(spec()).is_err());
        },
    ))
    .await;
    assert!(refused.is_err());
    assert_eq!(calls.load(Ordering::SeqCst), 1);
}
