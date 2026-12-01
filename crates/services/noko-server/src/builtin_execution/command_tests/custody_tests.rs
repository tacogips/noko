use super::*;
use noko_adapter::command_result::{AdmittedExecution, run_admitted_with_custody};
use std::sync::atomic::{AtomicBool, Ordering};

struct Custody(Arc<AtomicBool>);
impl Drop for Custody {
    fn drop(&mut self) {
        self.0.store(true, Ordering::SeqCst);
    }
}
struct Unverified;
impl ProcessRunner for Unverified {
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
        Box::pin(async {
            ProcessReport {
                result: Err(ProcrunError::Cancelled),
                shutdown: ShutdownProof::Unverified,
                owner: None,
            }
        })
    }
}
#[tokio::test]
async fn unverified_shutdown_retains_custody_and_fences_lifecycle() {
    let (temp, host, _, _) = fixture();
    let command = host.ports.command.as_ref().unwrap();
    let runner: Arc<dyn ProcessRunner> = Arc::new(Unverified);
    let released = Arc::new(AtomicBool::new(false));
    let custody = Arc::new(Custody(released.clone()));
    let cancel = CancellationToken::new();
    let result = run_admitted_with_custody(AdmittedExecution {
        lifecycle: &command.lifecycle,
        pool: &command.pool,
        runner: &runner,
        weight: 1,
        deadline: tokio::time::Instant::now() + Duration::from_secs(2),
        spec: CommandSpec::new(temp.path().join("synthetic-executable")),
        cancel: &cancel,
        custody: Some(custody.clone()),
    })
    .await;
    drop(custody);
    assert!(result.is_err());
    assert!(!released.load(Ordering::SeqCst));
    assert!(!command.lifecycle.teardown_verified());
}
