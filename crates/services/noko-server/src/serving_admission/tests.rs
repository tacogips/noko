use super::*;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, BufReader},
    sync::{mpsc, oneshot},
    time::timeout,
};

const TEST_WAIT: Duration = Duration::from_secs(2);

struct OnDrop(Option<oneshot::Sender<()>>);
impl Drop for OnDrop {
    fn drop(&mut self) {
        if let Some(tx) = self.0.take() {
            let _ = tx.send(());
        }
    }
}

async fn stubborn_task(scope: &GenerationScope) -> oneshot::Receiver<()> {
    let (ready, started) = oneshot::channel();
    let (done, dropped) = oneshot::channel();
    scope
        .spawn(async move {
            let _guard = OnDrop(Some(done));
            let _ = ready.send(());
            std::future::pending::<()>().await;
        })
        .unwrap();
    timeout(TEST_WAIT, started).await.unwrap().unwrap();
    dropped
}

async fn started(controller: &ServingController) -> Generation {
    controller
        .reload(|_, _| async { Ok::<_, ControllerError>(()) })
        .await
        .unwrap()
}
fn confirm(id: &str) -> Control {
    Control::Confirm {
        request_id: id.into(),
    }
}
fn close(id: &str, seconds: Option<i64>) -> Control {
    Control::Close {
        request_id: id.into(),
        lease_seconds: seconds,
    }
}

#[tokio::test]
async fn framing_and_stream_roundtrip() {
    let controller = ServingController::default();
    let generation = started(&controller).await;
    let (mut client, server) = tokio::io::duplex(1024);
    let (reader, mut writer) = tokio::io::split(server);
    let runner = tokio::spawn(async move {
        controller
            .serve(generation, &mut BufReader::new(reader), &mut writer)
            .await
    });
    let (read, mut write) = tokio::io::split(&mut client);
    write
        .write_all(&encode(&close("abc", None)).unwrap())
        .await
        .unwrap();
    let ack: Acknowledgement = read_frame(&mut BufReader::new(read))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        (ack.request_id.as_str(), ack.state, ack.running, ack.queued),
        ("abc", AdmissionState::Closed, 0, 0)
    );
    write.shutdown().await.unwrap();
    runner.await.unwrap().unwrap();
    assert_eq!(
        encode(&confirm("a")).unwrap(),
        b"{\"type\":\"admission-confirm\",\"requestId\":\"a\"}\n"
    );
    let oversized = vec![b'x'; MAX_FRAME_BYTES + 1];
    assert_eq!(
        read_frame::<_, Control>(&mut BufReader::new(oversized.as_slice()))
            .await
            .unwrap_err()
            .kind(),
        io::ErrorKind::InvalidData
    );
}
#[tokio::test]
async fn leases_and_real_counts() {
    let c = ServingController::default();
    let g = started(&c).await;
    let mut running = c.queue(g).unwrap();
    running.start().unwrap();
    let mut queued = c.queue(g).unwrap();
    let a = c.control(g, close("owner", Some(0))).unwrap();
    assert_eq!((a.running, a.queued), (1, 1));
    assert!(matches!(queued.start(), Err(ControllerError::Closed)));
    assert_eq!(
        c.control(g, confirm("wrong")).unwrap().state,
        AdmissionState::Expired
    );
    assert_eq!(
        c.control(g, confirm("owner")).unwrap().state,
        AdmissionState::Closed
    );
    c.control(
        g,
        Control::Open {
            request_id: "another".into(),
        },
    )
    .unwrap();
    queued.start().unwrap();
    drop(running);
    drop(queued);
    let a = c.control(g, confirm("owner")).unwrap();
    assert_eq!(
        (a.state, a.running, a.queued),
        (AdmissionState::Expired, 0, 0)
    );
}
#[tokio::test]
async fn reload_cancels_and_awaits_old_work_and_failure_preserves_old() {
    let c = ServingController::default();
    let (done_tx, done_rx) = tokio::sync::oneshot::channel();
    let old = c
        .reload(|_, scope| async move {
            let token = scope.cancellation_token();
            scope.spawn(async move {
                token.cancelled().await;
                let _ = done_tx.send(());
            })?;
            Ok::<_, ControllerError>(())
        })
        .await
        .unwrap();
    let mut session = c.queue(old).unwrap();
    assert!(
        c.reload(|_, _| async { Err::<(), _>(ControllerError::Closed) })
            .await
            .is_err()
    );
    assert_eq!(c.current(), Some(old));
    let new = started(&c).await;
    assert!(done_rx.await.is_ok());
    assert!(session.cancellation_token().is_cancelled());
    assert!(matches!(session.start(), Err(ControllerError::Stale)));
    assert!(matches!(
        c.control(old, confirm("old")),
        Err(ControllerError::Stale)
    ));
    assert_eq!(c.current(), Some(new));
}

#[tokio::test]
async fn expired_lease_reopens_admission() {
    let controller = ServingController::default();
    let generation = started(&controller).await;
    controller
        .control(generation, close("lease", Some(1)))
        .unwrap();
    tokio::time::sleep(Duration::from_millis(1100)).await;
    assert_eq!(
        controller
            .control(generation, confirm("lease"))
            .unwrap()
            .state,
        AdmissionState::Expired
    );
    let mut session = controller.queue(generation).unwrap();
    session.start().unwrap();
}

#[tokio::test]
async fn concurrent_drain_and_reload_cannot_touch_new_counts() {
    let controller = ServingController::default();
    let old = started(&controller).await;
    let sessions: Vec<_> = (0..32).map(|_| controller.queue(old).unwrap()).collect();
    let barrier = Arc::new(tokio::sync::Barrier::new(2));
    let waiter = barrier.clone();
    let drain = tokio::spawn(async move {
        waiter.wait().await;
        drop(sessions);
    });
    barrier.wait().await;
    let new = started(&controller).await;
    let mut current = controller.queue(new).unwrap();
    current.start().unwrap();
    drain.await.unwrap();
    let ack = controller.control(new, close("new", None)).unwrap();
    assert_eq!((ack.running, ack.queued), (1, 0));
    assert!(matches!(
        controller.control(
            old,
            Control::Open {
                request_id: "stale".into()
            }
        ),
        Err(ControllerError::Stale)
    ));
    assert_eq!(
        controller.control(new, confirm("new")).unwrap().state,
        AdmissionState::Closed
    );
}

#[tokio::test]
async fn cancelled_startup_aborts_spawned_work_and_preserves_current() {
    let controller = ServingController::default();
    let old = started(&controller).await;
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
    let (drop_tx, drop_rx) = tokio::sync::oneshot::channel();
    let copy = controller.clone();
    let reload = tokio::spawn(async move {
        copy.reload(|_, scope| async move {
            scope.spawn(async move {
                let _guard = OnDrop(Some(drop_tx));
                let _ = ready_tx.send(());
                std::future::pending::<()>().await;
            })?;
            std::future::pending::<Result<(), ControllerError>>().await
        })
        .await
    });
    ready_rx.await.unwrap();
    reload.abort();
    let _ = reload.await;
    tokio::time::timeout(Duration::from_secs(1), drop_rx)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(controller.current(), Some(old));
}

#[tokio::test]
async fn reload_aborts_registered_work_that_ignores_cancellation() {
    let controller = ServingController::default();
    let (ready, registered) = oneshot::channel();
    let old = controller
        .reload(|_, scope| async move {
            let mut drops = Vec::new();
            for _ in 0..8 {
                drops.push(stubborn_task(&scope).await);
            }
            assert!(ready.send((scope, drops)).is_ok());
            Ok::<_, ControllerError>(())
        })
        .await
        .unwrap();
    let (old_scope, drops) = registered.await.unwrap();
    let mut old_session = controller.queue(old).unwrap();
    let new = timeout(SHUTDOWN_GRACE * 3, started(&controller))
        .await
        .unwrap();
    for mut dropped in drops {
        dropped.try_recv().unwrap();
    }
    assert_eq!(controller.current(), Some(new));
    assert!(old_session.cancellation_token().is_cancelled());
    assert!(matches!(old_session.start(), Err(ControllerError::Stale)));
    assert!(matches!(
        old_scope.spawn(async {}),
        Err(ControllerError::Stale)
    ));
}

#[tokio::test]
async fn stop_cancels_a_backpressured_stream_and_aborts_a_blocked_sender() {
    let controller = ServingController::default();
    let (mut client, server) = tokio::io::duplex(256);
    let (mut server_reply, mut reply) = tokio::io::duplex(1);
    let (stream_result, stream_finished) = oneshot::channel();
    let (sender_ready, sender_started) = oneshot::channel();
    let (sender_done, mut sender_dropped) = oneshot::channel();
    let (tx, mut rx) = mpsc::channel(1);
    tx.try_send(1).unwrap();
    let copy = controller.clone();
    let old = controller
        .reload(|id, scope| async move {
            scope.spawn(async move {
                let result = copy
                    .serve(id, &mut BufReader::new(server), &mut server_reply)
                    .await;
                let _ = stream_result.send(result);
            })?;
            scope.spawn(async move {
                let _guard = OnDrop(Some(sender_done));
                let _ = sender_ready.send(());
                let _ = tx.send(2).await;
            })?;
            Ok::<_, ControllerError>(())
        })
        .await
        .unwrap();
    timeout(TEST_WAIT, sender_started).await.unwrap().unwrap();
    client
        .write_all(&encode(&close("backpressure", None)).unwrap())
        .await
        .unwrap();
    assert_eq!(
        timeout(TEST_WAIT, reply.read_u8()).await.unwrap().unwrap(),
        b'{'
    );
    timeout(TEST_WAIT, controller.stop()).await.unwrap();
    let error = stream_finished.await.unwrap().unwrap_err();
    assert!(matches!(
        error
            .get_ref()
            .and_then(|err| err.downcast_ref::<ControllerError>()),
        Some(ControllerError::Stale)
    ));
    sender_dropped.try_recv().unwrap();
    assert_eq!(rx.recv().await, Some(1));
    assert_eq!(rx.recv().await, None);
    assert_eq!(controller.current(), None);
    assert!(matches!(controller.queue(old), Err(ControllerError::Stale)));
}

#[tokio::test]
async fn failed_startup_aborts_never_ready_work_without_replacing_current() {
    let controller = ServingController::default();
    let old = started(&controller).await;
    let (ready, registered) = oneshot::channel();
    let result = timeout(
        TEST_WAIT,
        controller.reload(|_, scope| async move {
            let dropped = stubborn_task(&scope).await;
            assert!(ready.send((scope, dropped)).is_ok());
            Err::<(), _>(ControllerError::Closed)
        }),
    )
    .await
    .unwrap();
    assert!(matches!(result, Err(ControllerError::Closed)));
    let (failed_scope, mut dropped) = registered.await.unwrap();
    dropped.try_recv().unwrap();
    assert!(failed_scope.cancellation_token().is_cancelled());
    assert_eq!(controller.current(), Some(old));
    controller.queue(old).unwrap().start().unwrap();
}

#[tokio::test]
async fn cancelling_reload_after_publication_still_aborts_old_work() {
    let controller = ServingController::default();
    let (ready, registered) = oneshot::channel();
    let old = controller
        .reload(|_, scope| async move {
            let dropped = stubborn_task(&scope).await;
            assert!(ready.send((scope.cancellation_token(), dropped)).is_ok());
            Ok::<_, ControllerError>(())
        })
        .await
        .unwrap();
    let (old_token, dropped) = registered.await.unwrap();
    let copy = controller.clone();
    let reload = tokio::spawn(async move { started(&copy).await });
    timeout(TEST_WAIT, old_token.cancelled()).await.unwrap();
    let new = controller.current().unwrap();
    assert_ne!(new, old);
    reload.abort();
    assert!(reload.await.unwrap_err().is_cancelled());
    timeout(TEST_WAIT, dropped).await.unwrap().unwrap();
    assert!(matches!(
        controller.control(old, confirm("stale")),
        Err(ControllerError::Stale)
    ));
    assert_eq!(controller.current(), Some(new));
    timeout(TEST_WAIT, controller.stop()).await.unwrap();
    assert_eq!(controller.current(), None);
}

#[tokio::test]
async fn a_blocked_poll_cannot_extend_teardown_or_change_a_replacement() {
    let controller = ServingController::default();
    let (ready, scope) = oneshot::channel();
    let old = controller
        .reload(|_, scope| async move {
            assert!(ready.send(scope).is_ok());
            Ok::<_, ControllerError>(())
        })
        .await
        .unwrap();
    let scope = scope.await.unwrap();
    let (polled, entered) = oneshot::channel();
    let (release, blocked) = std::sync::mpsc::channel();
    let (finished, attempted) = oneshot::channel();
    let (exit, keep_runtime_alive) = oneshot::channel();
    let copy = controller.clone();
    let thread = std::thread::spawn(move || {
        tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap()
            .block_on(async move {
                scope
                    .spawn(async move {
                        let _ = polled.send(());
                        // Deliberately violate the async-work contract. Tokio cannot
                        // interrupt a currently executing synchronous section.
                        if blocked.recv().is_ok() {
                            let result = copy.control(old, close("stale task", None));
                            let _ = finished.send(result);
                        }
                    })
                    .unwrap();
                let _ = keep_runtime_alive.await;
            });
    });
    timeout(TEST_WAIT, entered).await.unwrap().unwrap();
    timeout(TEST_WAIT, controller.stop()).await.unwrap();
    let new = timeout(TEST_WAIT, started(&controller)).await.unwrap();
    release.send(()).unwrap();
    assert!(matches!(
        timeout(TEST_WAIT, attempted).await.unwrap().unwrap(),
        Err(ControllerError::Stale)
    ));
    assert_eq!(
        controller
            .control(new, confirm("stale task"))
            .unwrap()
            .state,
        AdmissionState::Expired
    );
    exit.send(()).unwrap();
    thread.join().unwrap();
}

#[tokio::test]
async fn idle_stream_stops_when_generation_replaced() {
    let controller = ServingController::default();
    let old = started(&controller).await;
    let (_client, server) = tokio::io::duplex(32);
    let (read, mut write) = tokio::io::split(server);
    let copy = controller.clone();
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
    let stream = tokio::spawn(async move {
        let _ = ready_tx.send(());
        copy.serve(old, &mut BufReader::new(read), &mut write).await
    });
    ready_rx.await.unwrap();
    started(&controller).await;
    assert!(
        tokio::time::timeout(Duration::from_secs(1), stream)
            .await
            .unwrap()
            .unwrap()
            .is_err()
    );
}

#[test]
fn encoding_rejects_oversize_serialized_data() {
    let frame = confirm(&"x".repeat(MAX_FRAME_BYTES));
    assert!(encode(&frame).is_err());
}
