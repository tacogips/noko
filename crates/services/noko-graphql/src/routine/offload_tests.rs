use std::{
    future::poll_fn,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    task::Poll,
};

use tokio::sync::{Semaphore, oneshot};

use super::run_bounded;

#[tokio::test]
async fn dropped_request_keeps_started_operation_admitted_until_it_exits() {
    let slots = Arc::new(Semaphore::new(1));
    let (entered, started) = oneshot::channel();
    let (release, wait) = oneshot::channel();
    let mut operation = Box::pin(run_bounded(&slots, || {
        entered.send(()).unwrap();
        let _ = wait.blocking_recv();
        Ok(())
    }));
    tokio::select! {
        result = &mut operation => panic!("blocking operation returned early: {result:?}"),
        result = started => result.unwrap(),
    }
    drop(operation);

    let overload = run_bounded(&slots, || Ok(())).await.unwrap_err();
    assert_eq!(overload.message, "routine operation capacity exhausted");
    release.send(()).unwrap();
    drop(slots.acquire().await.unwrap());
    run_bounded(&slots, || Ok(())).await.unwrap();
}

#[test]
fn dropped_request_aborts_queued_operation_before_dispatch() {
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

            let slots = Arc::new(Semaphore::new(1));
            let touched = Arc::new(AtomicBool::new(false));
            let dispatched = Arc::clone(&touched);
            let mut queued = Box::pin(run_bounded(&slots, move || {
                dispatched.store(true, Ordering::SeqCst);
                Ok(())
            }));
            poll_fn(|cx| {
                assert!(queued.as_mut().poll(cx).is_pending());
                Poll::Ready(())
            })
            .await;
            assert_eq!(slots.available_permits(), 0);
            drop(queued);

            release.send(()).unwrap();
            blocker.await.unwrap();
            drop(slots.acquire().await.unwrap());
            assert!(!touched.load(Ordering::SeqCst));
        });
}
