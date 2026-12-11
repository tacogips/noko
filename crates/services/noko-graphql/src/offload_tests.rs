use super::{offload, offload_to_completion};
use std::{
    future::{Future, poll_fn},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    task::{Context, Poll, Waker},
    time::Duration,
};
use tokio::sync::oneshot;

#[test]
fn offload_does_not_block_current_thread_runtime() {
    tokio::runtime::Builder::new_current_thread()
        .build()
        .unwrap()
        .block_on(async {
            let (tx, rx) = mpsc::channel();
            tokio::spawn(async move {
                tx.send(42).unwrap();
            });
            let result = offload(
                || (),
                move || rx.recv_timeout(Duration::from_secs(10)).map_err(|_| ()),
            )
            .await;
            assert_eq!(result, Ok(42));
        });
}

#[test]
fn dropped_offload_aborts_queued_operation() {
    tokio::runtime::Builder::new_current_thread()
        .max_blocking_threads(1)
        .build()
        .unwrap()
        .block_on(async {
            let (entered, started) = oneshot::channel();
            let (release, wait) = oneshot::channel();
            let blocker = tokio::task::spawn_blocking(move || {
                entered.send(()).unwrap();
                let _ = wait.blocking_recv();
            });
            started.await.unwrap();
            let touched = Arc::new(AtomicBool::new(false));
            let dispatched = Arc::clone(&touched);
            let mut queued = Box::pin(offload(
                || (),
                move || {
                    dispatched.store(true, Ordering::SeqCst);
                    Ok(())
                },
            ));
            poll_fn(|cx| {
                assert!(queued.as_mut().poll(cx).is_pending());
                Poll::Ready(())
            })
            .await;
            drop(queued);
            release.send(()).unwrap();
            blocker.await.unwrap();
            tokio::task::spawn_blocking(|| ()).await.unwrap();
            assert!(!touched.load(Ordering::SeqCst));
        });
}

#[test]
fn offload_to_completion_runs_queued_operation_after_drop() {
    tokio::runtime::Builder::new_current_thread()
        .max_blocking_threads(1)
        .build()
        .unwrap()
        .block_on(async {
            let (entered, started) = oneshot::channel();
            let (release, wait) = oneshot::channel();
            let blocker = tokio::task::spawn_blocking(move || {
                entered.send(()).unwrap();
                let _ = wait.blocking_recv();
            });
            started.await.unwrap();
            let (done, finished) = oneshot::channel();
            let mut queued = Box::pin(offload_to_completion(
                || (),
                move || {
                    done.send(()).unwrap();
                    Ok(())
                },
            ));
            poll_fn(|cx| {
                assert!(queued.as_mut().poll(cx).is_pending());
                Poll::Ready(())
            })
            .await;
            drop(queued);
            release.send(()).unwrap();
            blocker.await.unwrap();
            finished.await.unwrap();
        });
}

#[test]
fn offload_without_runtime_returns_failure() {
    let mut future = Box::pin(offload(|| 17, || -> Result<(), i32> { Ok(()) }));
    assert_eq!(
        future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop())),
        Poll::Ready(Err(17))
    );
}

#[tokio::test]
async fn offload_propagates_panic() {
    let result = tokio::spawn(offload(|| (), || -> Result<(), ()> { panic!("boom") })).await;
    assert!(result.unwrap_err().is_panic());
}

#[tokio::test]
async fn dropped_offload_keeps_started_operation_running() {
    let (entered, started) = oneshot::channel();
    let (release, wait) = oneshot::channel();
    let (done, finished) = oneshot::channel();
    let mut operation = Box::pin(offload(
        || (),
        move || {
            entered.send(()).unwrap();
            wait.blocking_recv().unwrap();
            done.send(()).unwrap();
            Ok(())
        },
    ));
    tokio::select! {
        result = &mut operation => panic!("operation returned early: {result:?}"),
        result = started => result.unwrap(),
    }
    drop(operation);
    release.send(()).unwrap();
    finished.await.unwrap();
}
