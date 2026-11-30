#![cfg(unix)]

use noko_procrun::{
    CommandSpec, ProcessRunner, ShutdownProof, SystemProcessRunner, TerminationProfile,
};
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn proof_distinguishes_no_start_and_confirmed_group_shutdown() {
    let runner = SystemProcessRunner;
    let cancel = CancellationToken::new();
    cancel.cancel();
    let never = runner
        .run_with_shutdown(CommandSpec::new("/bin/cat"), cancel)
        .await;
    assert!(never.result.is_err());
    assert_eq!(never.shutdown, ShutdownProof::NeverStarted);
    assert!(never.owner.is_none());

    let stopped = runner
        .run_with_shutdown(CommandSpec::new("/bin/cat"), CancellationToken::new())
        .await;
    assert!(stopped.result.is_ok(), "{:?}", stopped.result);
    assert_eq!(stopped.shutdown, ShutdownProof::ConfirmedStopped);
    assert!(stopped.owner.is_none());
}

#[tokio::test]
async fn await_owner_does_not_claim_group_shutdown() {
    let mut spec = CommandSpec::new("/bin/cat");
    spec.termination = TerminationProfile::AwaitOwner;
    let report = SystemProcessRunner
        .run_with_shutdown(spec, CancellationToken::new())
        .await;
    assert!(report.result.is_ok(), "{:?}", report.result);
    assert_eq!(report.shutdown, ShutdownProof::Unverified);
    assert!(
        report
            .owner
            .as_ref()
            .and_then(|owner| owner.process_group())
            .is_some()
    );
}

#[tokio::test]
async fn timeout_confirms_process_tree_shutdown_before_returning() {
    let mut spec = CommandSpec::new("/bin/sleep");
    spec.args.push("30".into());
    spec.deadline = Some(chrono::Utc::now() + chrono::Duration::milliseconds(100));
    let report = SystemProcessRunner
        .run_with_shutdown(spec, CancellationToken::new())
        .await;
    assert!(matches!(
        report.result,
        Err(noko_procrun::ProcrunError::Timeout)
    ));
    assert_eq!(report.shutdown, ShutdownProof::ConfirmedStopped);
}

#[tokio::test]
async fn dropping_run_future_keeps_owner_and_allows_confirmed_stop() {
    use std::sync::{Arc, Mutex};
    let owner = Arc::new(Mutex::new(None));
    let captured = owner.clone();
    let observer = Arc::new(move |value| *captured.lock().unwrap() = Some(value));
    let mut spec = CommandSpec::new("/bin/sleep");
    spec.args.push("30".into());
    let runner = SystemProcessRunner;
    let mut run = runner.run_with_owner(spec, CancellationToken::new(), observer);
    std::future::poll_fn(|cx| {
        assert!(run.as_mut().poll(cx).is_pending());
        std::task::Poll::Ready(())
    })
    .await;
    drop(run);
    let owner = owner
        .lock()
        .unwrap()
        .take()
        .expect("owner published before yielding");
    assert!(owner.child_id().is_some());
    owner.stop_and_wait().await.unwrap();
}
